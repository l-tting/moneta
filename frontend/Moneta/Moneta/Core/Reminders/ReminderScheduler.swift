import Foundation
import Observation
import UserNotifications

/// The parts of UNUserNotificationCenter the scheduler uses, so tests can
/// substitute a fake.
protocol NotificationCenterClient: AnyObject, Sendable {
    func authorizationStatus() async -> UNAuthorizationStatus
    func requestAuthorization() async throws -> Bool
    func pendingRequests() async -> [UNNotificationRequest]
    func add(_ request: UNNotificationRequest) async throws
    func removePending(identifiers: [String])
    /// Notifications this device has delivered that are still in Notification Centre.
    func deliveredNotifications() async -> [InboxNotification]
}

final class SystemNotificationCenter: NotificationCenterClient, @unchecked Sendable {
    private var center: UNUserNotificationCenter { .current() }

    func authorizationStatus() async -> UNAuthorizationStatus { await center.notificationSettings().authorizationStatus }
    func requestAuthorization() async throws -> Bool { try await center.requestAuthorization(options: [.alert, .sound, .badge]) }
    func pendingRequests() async -> [UNNotificationRequest] { await center.pendingNotificationRequests() }
    func add(_ request: UNNotificationRequest) async throws { try await center.add(request) }
    func removePending(identifiers: [String]) { center.removePendingNotificationRequests(withIdentifiers: identifiers) }
    func deliveredNotifications() async -> [InboxNotification] {
        await center.deliveredNotifications().map {
            InboxNotification(id: $0.request.identifier, title: $0.request.content.title,
                              body: $0.request.content.body, date: $0.date)
        }
    }
}

/// One reminder to schedule.
struct PlannedReminder: Equatable, Sendable {
    let identifier: String
    let paymentID: UUID
    let daysBefore: Int
    /// Wall-clock components in the device's time zone (no time zone set, so
    /// the trigger follows the device if it travels).
    let fireComponents: DateComponents
    let fireDate: Date
    let title: String
    let body: String
}

/// Pure planning of payment reminders: 7 and 3 days before each unpaid due
/// date, at 09:00 device time. Identifiers are deterministic per payment and
/// interval, so scheduling the same plan twice replaces rather than
/// duplicates (D39).
enum ReminderPlanner {
    static let identifierPrefix = "moneta.recurring."
    static let daysBefore = [7, 3]
    static let hour = 9
    /// iOS keeps at most 64 pending local notifications per app; stay below.
    static let maxPending = 48

    static func identifier(paymentID: UUID, daysBefore: Int) -> String {
        "\(identifierPrefix)\(paymentID.uuidString.lowercased()).\(daysBefore)d"
    }

    static func identifiers(paymentID: UUID) -> [String] {
        daysBefore.map { identifier(paymentID: paymentID, daysBefore: $0) }
    }

    static func body(name: String, daysBefore: Int) -> String { "\(name) payment is due in \(daysBefore) days." }

    static func plan(payments: [RecurringPayment], now: Date, calendar: Calendar) -> [PlannedReminder] {
        var seen = Set<UUID>()
        var out: [PlannedReminder] = []
        for p in payments where p.status == .pending && seen.insert(p.id).inserted {
            // The server already moved the 31st to the month's last day.
            guard let due = calendar.date(from: DateComponents(year: p.dueDate.year, month: p.dueDate.month,
                                                                 day: p.dueDate.day, hour: hour)) else { continue }
            // Only the reminders chosen for this expense (default: both).
            let chosen = daysBefore.filter { (p.reminderDays ?? daysBefore).contains($0) }
            for days in chosen {
                guard let fire = calendar.date(byAdding: .day, value: -days, to: due), fire > now else { continue }
                out.append(PlannedReminder(
                    identifier: identifier(paymentID: p.id, daysBefore: days), paymentID: p.id, daysBefore: days,
                    fireComponents: calendar.dateComponents([.year, .month, .day, .hour, .minute], from: fire),
                    fireDate: fire, title: "Upcoming payment", body: body(name: p.name, daysBefore: days)))
            }
        }
        out.sort { ($0.fireDate, $0.identifier) < ($1.fireDate, $1.identifier) }
        return Array(out.prefix(maxPending))
    }
}

/// Keeps the device's scheduled reminders in line with the server: reminders
/// exist only for unpaid payments of active expenses with reminders on.
/// Reconciled on launch, when the app becomes active, and after every write.
@MainActor
@Observable
final class ReminderScheduler {
    enum Permission: Equatable { case notDetermined, denied, allowed }

    private(set) var permission: Permission = .notDetermined
    private let center: NotificationCenterClient
    /// Days of upcoming payments to schedule from (iOS limits pending reminders).
    static let windowDays = 45

    init(center: NotificationCenterClient = SystemNotificationCenter()) { self.center = center }

    func refreshPermission() async {
        switch await center.authorizationStatus() {
        case .authorized, .provisional, .ephemeral: permission = .allowed
        case .denied: permission = .denied
        case .notDetermined: permission = .notDetermined
        @unknown default: permission = .denied
        }
    }

    /// Asks only when the user turns a reminder on and hasn't been asked yet.
    @discardableResult
    func requestPermissionIfNeeded() async -> Permission {
        await refreshPermission()
        if permission == .notDetermined {
            let granted = (try? await center.requestAuthorization()) ?? false
            permission = granted ? .allowed : .denied
        }
        return permission
    }

    func reconcile(api: MonetaAPI, now: Date = Date(), calendar: Calendar = .current) async {
        await refreshPermission()
        guard permission == .allowed else {
            // Nothing can be delivered; don't leave stale requests behind.
            await removeAll()
            return
        }
        guard let upcoming = try? await api.upcomingRecurringPayments(days: Self.windowDays) else {
            return // offline: keep what's scheduled; the next reconcile fixes it
        }
        await apply(ReminderPlanner.plan(payments: upcoming.payments, now: now, calendar: calendar))
    }

    /// Makes the pending reminders exactly the plan.
    func apply(_ plan: [PlannedReminder]) async {
        let wanted = Set(plan.map(\.identifier))
        let ours = await center.pendingRequests().map(\.identifier).filter { $0.hasPrefix(ReminderPlanner.identifierPrefix) }
        let stale = ours.filter { !wanted.contains($0) }
        if !stale.isEmpty { center.removePending(identifiers: stale) }
        for r in plan {
            let content = UNMutableNotificationContent()
            content.title = r.title
            content.body = r.body
            content.sound = .default
            content.threadIdentifier = "moneta.recurring"
            let trigger = UNCalendarNotificationTrigger(dateMatching: r.fireComponents, repeats: false)
            // Same identifier replaces any earlier request: no duplicates.
            try? await center.add(UNNotificationRequest(identifier: r.identifier, content: content, trigger: trigger))
        }
    }

    /// Cancels the remaining reminders of a payment right away (e.g. paid).
    func cancel(paymentID: UUID) {
        center.removePending(identifiers: ReminderPlanner.identifiers(paymentID: paymentID))
    }

    func removeAll() async {
        let ours = await center.pendingRequests().map(\.identifier).filter { $0.hasPrefix(ReminderPlanner.identifierPrefix) }
        if !ours.isEmpty { center.removePending(identifiers: ours) }
    }
}

#if DEBUG
/// UI tests only (`-MonetaIsolatedSession`): schedules and reads nothing, so a
/// test user can't cancel or add the simulator user's real reminders.
final class IsolatedNotificationCenter: NotificationCenterClient, @unchecked Sendable {
    func authorizationStatus() async -> UNAuthorizationStatus { .denied }
    func requestAuthorization() async throws -> Bool { false }
    func pendingRequests() async -> [UNNotificationRequest] { [] }
    func add(_ request: UNNotificationRequest) async throws {}
    func removePending(identifiers: [String]) {}
    func deliveredNotifications() async -> [InboxNotification] { [] }
}
#endif
