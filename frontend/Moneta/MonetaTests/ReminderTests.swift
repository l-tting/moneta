import UserNotifications
import XCTest
@testable import Moneta

/// In-memory stand-in for UNUserNotificationCenter.
final class FakeNotificationCenter: NotificationCenterClient, @unchecked Sendable {
    var status: UNAuthorizationStatus
    var grant: Bool
    var authorizationRequests = 0
    var requests: [String: UNNotificationRequest] = [:]
    var addCalls = 0

    init(status: UNAuthorizationStatus = .authorized, grant: Bool = true) {
        self.status = status
        self.grant = grant
    }

    func authorizationStatus() async -> UNAuthorizationStatus { status }
    func requestAuthorization() async throws -> Bool {
        authorizationRequests += 1
        status = grant ? .authorized : .denied
        return grant
    }
    func pendingRequests() async -> [UNNotificationRequest] { Array(requests.values) }
    func add(_ request: UNNotificationRequest) async throws {
        addCalls += 1
        requests[request.identifier] = request // same identifier replaces, like iOS
    }
    func removePending(identifiers: [String]) { identifiers.forEach { requests[$0] = nil } }
    var delivered: [InboxNotification] = []
    func deliveredNotifications() async -> [InboxNotification] { delivered }
}

@MainActor
final class ReminderTests: XCTestCase {
    private func calendar(_ tz: String = "Africa/Nairobi") -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: tz)!
        return c
    }

    private func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 9, cal: Calendar? = nil) -> Date {
        (cal ?? calendar()).date(from: DateComponents(year: y, month: m, day: d, hour: h))!
    }

    private func payment(_ name: String = "Netflix", due: LocalDate, status: RecurringPaymentStatus = .pending,
                         id: UUID = UUID()) -> RecurringPayment {
        RecurringPayment(id: id, recurringExpenseId: UUID(), name: name,
                         month: String(format: "%04d-%02d", due.year, due.month), dueDate: due,
                         expectedAmount: 110_000, currency: "KES", categoryId: UUID(), status: status,
                         paidAmount: nil, paymentDate: nil, accountId: nil, transactionId: nil, version: 1)
    }

    private func days(_ plan: [PlannedReminder]) -> [String] {
        plan.map { String(format: "%04d-%02d-%02d %02d:00 (%dd)", $0.fireComponents.year!, $0.fireComponents.month!,
                          $0.fireComponents.day!, $0.fireComponents.hour!, $0.daysBefore) }
    }

    func testSevenAndThreeDaysBeforeAcrossYearEnd() {
        // Netflix due 4 January: 28 December and 1 January.
        let p = payment(due: LocalDate(year: 2027, month: 1, day: 4))
        let plan = ReminderPlanner.plan(payments: [p], now: date(2026, 12, 20), calendar: calendar())
        XCTAssertEqual(days(plan), ["2026-12-28 09:00 (7d)", "2027-01-01 09:00 (3d)"])
        XCTAssertEqual(plan.map(\.body), ["Netflix payment is due in 7 days.", "Netflix payment is due in 3 days."])
        XCTAssertEqual(plan.map(\.identifier), ReminderPlanner.identifiers(paymentID: p.id))
    }

    func testMonthEndsAndLeapYears() {
        let cal = calendar()
        // A bill due on the 31st arrives from the server as the month's last day.
        let feb = ReminderPlanner.plan(payments: [payment(due: LocalDate(year: 2027, month: 2, day: 28))],
                                       now: date(2027, 2, 1), calendar: cal)
        XCTAssertEqual(days(feb), ["2027-02-21 09:00 (7d)", "2027-02-25 09:00 (3d)"])
        let leapFeb = ReminderPlanner.plan(payments: [payment(due: LocalDate(year: 2028, month: 2, day: 29))],
                                           now: date(2028, 2, 1), calendar: cal)
        XCTAssertEqual(days(leapFeb), ["2028-02-22 09:00 (7d)", "2028-02-26 09:00 (3d)"])
        // Crossing back over February: 4 March.
        XCTAssertEqual(days(ReminderPlanner.plan(payments: [payment(due: LocalDate(year: 2027, month: 3, day: 4))],
                                                 now: date(2027, 2, 1), calendar: cal)),
                       ["2027-02-25 09:00 (7d)", "2027-03-01 09:00 (3d)"])
        XCTAssertEqual(days(ReminderPlanner.plan(payments: [payment(due: LocalDate(year: 2028, month: 3, day: 4))],
                                                 now: date(2028, 2, 1), calendar: cal)),
                       ["2028-02-26 09:00 (7d)", "2028-03-01 09:00 (3d)"])
        let april = ReminderPlanner.plan(payments: [payment(due: LocalDate(year: 2027, month: 4, day: 30))],
                                         now: date(2027, 4, 1), calendar: cal)
        XCTAssertEqual(days(april), ["2027-04-23 09:00 (7d)", "2027-04-27 09:00 (3d)"])
    }

    func testOnlyChosenRemindersAreScheduled() {
        var p = payment(due: LocalDate(year: 2027, month: 1, day: 4))
        p.reminderDays = [3]
        XCTAssertEqual(days(ReminderPlanner.plan(payments: [p], now: date(2026, 12, 20), calendar: calendar())),
                       ["2027-01-01 09:00 (3d)"])
        p.reminderDays = [7]
        XCTAssertEqual(days(ReminderPlanner.plan(payments: [p], now: date(2026, 12, 20), calendar: calendar())),
                       ["2026-12-28 09:00 (7d)"])
        p.reminderDays = []
        XCTAssertTrue(ReminderPlanner.plan(payments: [p], now: date(2026, 12, 20), calendar: calendar()).isEmpty)
    }

    func testPastRemindersAreSkipped() {
        let p = payment(due: LocalDate(year: 2027, month: 1, day: 4))
        XCTAssertEqual(days(ReminderPlanner.plan(payments: [p], now: date(2026, 12, 30), calendar: calendar())),
                       ["2027-01-01 09:00 (3d)"])
        XCTAssertTrue(ReminderPlanner.plan(payments: [p], now: date(2027, 1, 2), calendar: calendar()).isEmpty)
    }

    func testOnlyUnpaidPendingPaymentsAndNoDuplicates() {
        let due = LocalDate(year: 2027, month: 1, day: 20)
        let id = UUID()
        let plan = ReminderPlanner.plan(payments: [
            payment(due: due, id: id), payment(due: due, id: id), // the same payment twice
            payment("Paid", due: due, status: .paid),
            payment("Overdue", due: due, status: .overdue),
            payment("Paused", due: due, status: .skipped),
            payment("Removed", due: due, status: .cancelled),
        ], now: date(2027, 1, 1), calendar: calendar())
        XCTAssertEqual(plan.count, 2)
        XCTAssertEqual(Set(plan.map(\.identifier)).count, 2)
        XCTAssertTrue(plan.allSatisfy { $0.paymentID == id })
    }

    func testRespectsPendingLimit() {
        let ps = (1...40).map { _ in payment(due: LocalDate(year: 2027, month: 1, day: 28)) }
        let plan = ReminderPlanner.plan(payments: ps, now: date(2027, 1, 1), calendar: calendar())
        XCTAssertEqual(plan.count, ReminderPlanner.maxPending)
        XCTAssertLessThan(ReminderPlanner.maxPending, 64, "iOS keeps at most 64 pending notifications")
    }

    func testUsesDeviceTimeZoneWallClock() {
        let p = payment(due: LocalDate(year: 2027, month: 1, day: 4))
        let nairobi = ReminderPlanner.plan(payments: [p], now: date(2026, 12, 1), calendar: calendar("Africa/Nairobi"))
        let newYork = ReminderPlanner.plan(payments: [p], now: date(2026, 12, 1), calendar: calendar("America/New_York"))
        XCTAssertEqual(days(nairobi), days(newYork), "09:00 local wherever the device is")
        XCTAssertNil(nairobi.first?.fireComponents.timeZone, "no fixed zone: the trigger follows the device")
        XCTAssertNotEqual(nairobi.first?.fireDate, newYork.first?.fireDate)
    }

    func testApplyReplacesStaleAndNeverDuplicates() async {
        let center = FakeNotificationCenter()
        let scheduler = ReminderScheduler(center: center)
        let staleID = ReminderPlanner.identifier(paymentID: UUID(), daysBefore: 7) // e.g. paid elsewhere
        try? await center.add(UNNotificationRequest(identifier: staleID, content: UNMutableNotificationContent(), trigger: nil))
        try? await center.add(UNNotificationRequest(identifier: "someone-else", content: UNMutableNotificationContent(), trigger: nil))
        let p = payment(due: LocalDate(year: 2027, month: 1, day: 20))
        let plan = ReminderPlanner.plan(payments: [p], now: date(2027, 1, 1), calendar: calendar())

        await scheduler.apply(plan)
        await scheduler.apply(plan) // reconciling twice changes nothing
        XCTAssertEqual(Set(center.requests.keys), Set(plan.map(\.identifier) + ["someone-else"]))
        let trigger = center.requests[plan[0].identifier]?.trigger as? UNCalendarNotificationTrigger
        XCTAssertEqual(trigger?.dateComponents.day, 13)
        XCTAssertEqual(trigger?.repeats, false)
        XCTAssertEqual(center.requests[plan[1].identifier]?.content.body, "Netflix payment is due in 3 days.")

        // Marking paid cancels both reminders immediately.
        scheduler.cancel(paymentID: p.id)
        XCTAssertEqual(Set(center.requests.keys), ["someone-else"])
        // An empty plan (removed, paused or reminders off) clears ours only.
        await scheduler.apply(plan)
        await scheduler.apply([])
        XCTAssertEqual(Set(center.requests.keys), ["someone-else"])
    }

    func testPermissionDeniedSchedulesNothing() async {
        let center = FakeNotificationCenter(status: .denied)
        let scheduler = ReminderScheduler(center: center)
        try? await center.add(UNNotificationRequest(identifier: ReminderPlanner.identifier(paymentID: UUID(), daysBefore: 3),
                                                     content: UNMutableNotificationContent(), trigger: nil))
        await scheduler.reconcile(api: MonetaAPI(client: APIClient(tokenStore: InMemoryTokenStore())))
        XCTAssertEqual(scheduler.permission, .denied)
        XCTAssertTrue(center.requests.isEmpty, "nothing is pretended to be scheduled")
        // Asking again doesn't re-prompt once denied (iOS wouldn't show it).
        let result = await scheduler.requestPermissionIfNeeded()
        XCTAssertEqual(result, .denied)
        XCTAssertEqual(center.authorizationRequests, 0)
    }

    func testPermissionRequestedOnlyWhenUndetermined() async {
        let center = FakeNotificationCenter(status: .notDetermined, grant: true)
        let scheduler = ReminderScheduler(center: center)
        let first = await scheduler.requestPermissionIfNeeded()
        let second = await scheduler.requestPermissionIfNeeded()
        XCTAssertEqual(first, .allowed)
        XCTAssertEqual(second, .allowed)
        XCTAssertEqual(center.authorizationRequests, 1)
    }
}
