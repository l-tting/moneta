import Foundation
import Observation

/// A notification shown in the in-app panel.
struct InboxNotification: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let body: String
    let date: Date
}

/// The notifications panel's data: the notifications Moneta has delivered on
/// this device (today, payment reminders for recurring expenses), newest
/// first, with read/unread state kept on the device.
///
/// There is no server-side notification store yet, so this lists only what
/// iOS still holds in Notification Centre for Moneta; notifications the user
/// clears there drop out of the list.
@MainActor
@Observable
final class NotificationInbox {
    private(set) var items: [InboxNotification] = []
    private(set) var readIDs: Set<String>
    private let center: NotificationCenterClient
    private let defaults: UserDefaults
    private static let readKey = "moneta.notifications.read"

    init(center: NotificationCenterClient = SystemNotificationCenter(), defaults: UserDefaults = .standard) {
        self.center = center
        self.defaults = defaults
        readIDs = Set(defaults.stringArray(forKey: Self.readKey) ?? [])
    }

    var unreadCount: Int { items.filter { !readIDs.contains($0.id) }.count }
    func isRead(_ item: InboxNotification) -> Bool { readIDs.contains(item.id) }

    func refresh() async {
        items = await center.deliveredNotifications().sorted { ($0.date, $0.id) > ($1.date, $1.id) }
        // Forget read markers for notifications that no longer exist.
        let present = Set(items.map(\.id))
        let kept = readIDs.intersection(present)
        if kept != readIDs { readIDs = kept; save() }
    }

    func markRead(_ item: InboxNotification) {
        guard !readIDs.contains(item.id) else { return }
        readIDs.insert(item.id)
        save()
    }

    func markAllRead() {
        readIDs.formUnion(items.map(\.id))
        save()
    }

    /// Signing out: forget this user's read markers.
    func reset() {
        items = []
        readIDs = []
        defaults.removeObject(forKey: Self.readKey)
    }

    private func save() { defaults.set(Array(readIDs), forKey: Self.readKey) }
}
