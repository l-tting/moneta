import XCTest
@testable import Moneta

@MainActor
final class ProfileAndInboxTests: XCTestCase {
    private func defaults() -> UserDefaults {
        let name = "moneta.tests.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    private func note(_ id: String, minutesAgo: Double) -> InboxNotification {
        InboxNotification(id: id, title: "Upcoming payment", body: "\(id) payment is due in 3 days.",
                          date: Date().addingTimeInterval(-minutesAgo * 60))
    }

    func testInboxIsNewestFirstWithUnreadState() async {
        let center = FakeNotificationCenter()
        center.delivered = [note("old", minutesAgo: 600), note("new", minutesAgo: 5), note("mid", minutesAgo: 60)]
        let store = defaults()
        let inbox = NotificationInbox(center: center, defaults: store)
        await inbox.refresh()
        XCTAssertEqual(inbox.items.map(\.id), ["new", "mid", "old"])
        XCTAssertEqual(inbox.unreadCount, 3)

        inbox.markRead(inbox.items[0])
        XCTAssertTrue(inbox.isRead(inbox.items[0]))
        XCTAssertEqual(inbox.unreadCount, 2)

        // Read state survives a relaunch (same device storage).
        let again = NotificationInbox(center: center, defaults: store)
        await again.refresh()
        XCTAssertEqual(again.unreadCount, 2)
        again.markAllRead()
        XCTAssertEqual(again.unreadCount, 0)

        // Cleared from Notification Centre: gone, and its read marker is forgotten.
        center.delivered = [note("mid", minutesAgo: 60)]
        await again.refresh()
        XCTAssertEqual(again.items.map(\.id), ["mid"])
        XCTAssertEqual(again.readIDs, ["mid"])

        again.reset()
        XCTAssertTrue(again.items.isEmpty)
        XCTAssertTrue(again.readIDs.isEmpty)
    }

    func testEmptyInbox() async {
        let inbox = NotificationInbox(center: FakeNotificationCenter(), defaults: defaults())
        await inbox.refresh()
        XCTAssertTrue(inbox.items.isEmpty)
        XCTAssertEqual(inbox.unreadCount, 0)
    }

    private func user(name: String = "Brian Letting", tz: String = "Africa/Nairobi") throws -> User {
        let json = """
        {"id":"0193f0a4-1111-7000-8000-000000000001","email":"brian@example.com","display_name":"\(name)",
         "base_currency":"KES","timezone":"\(tz)","created_at":"2026-12-01T10:00:00Z","version":4}
        """
        return try JSONCoding.makeDecoder().decode(User.self, from: Data(json.utf8))
    }

    func testEditProfileValidationAndRequest() throws {
        let m = EditProfileViewModel(user: try user())
        XCTAssertEqual(m.name, "Brian Letting", "prepopulated")
        XCTAssertFalse(m.hasChanges)

        m.name = "   "
        XCTAssertNil(m.makeRequest())
        XCTAssertEqual(m.nameError, "Enter your name.")
        m.name = String(repeating: "a", count: 101)
        XCTAssertNil(m.makeRequest())
        XCTAssertNotNil(m.nameError)

        m.name = " Brian K. "
        let r = try XCTUnwrap(m.makeRequest())
        XCTAssertEqual(r.displayName, "Brian K.")
        XCTAssertNil(r.timezone, "unchanged fields aren't sent")
        XCTAssertEqual(r.version, 4)

        m.name = "Brian Letting"
        m.timezone = "Europe/London"
        let tz = try XCTUnwrap(m.makeRequest())
        XCTAssertNil(tz.displayName)
        XCTAssertEqual(tz.timezone, "Europe/London")
        m.timezone = "Mars/Olympus"
        XCTAssertNil(m.makeRequest())
    }

    func testChangePasswordRules() {
        let m = ChangePasswordViewModel()
        XCTAssertFalse(m.isValid)
        m.current = "old password 1"
        m.new = "short"
        XCTAssertEqual(m.newError, "Use at least 8 characters.")
        m.new = "old password 1"
        XCTAssertEqual(m.newError, "Choose a password different from your current one.")
        m.new = "brand new password"
        XCTAssertNil(m.newError)
        m.confirm = "brand new passw0rd"
        XCTAssertEqual(m.confirmError, "The passwords don't match.")
        m.confirm = "brand new password"
        XCTAssertNil(m.confirmError)
        XCTAssertTrue(m.isValid)
        XCTAssertFalse(m.canSubmit, "disabled until the server supports password changes")
        m.new = String(repeating: "x", count: 129)
        XCTAssertEqual(m.newError, "Use at most 128 characters.")
        m.clear()
        XCTAssertTrue(m.current.isEmpty && m.new.isEmpty && m.confirm.isEmpty)
    }

    func testProfileInitial() {
        XCTAssertEqual(profileInitial(name: "Brian Letting", email: "b@example.com"), "B")
        XCTAssertEqual(profileInitial(name: "  zara ", email: nil), "Z", "trimmed and uppercased")
        XCTAssertEqual(profileInitial(name: "émile", email: nil), "É")
        XCTAssertEqual(profileInitial(name: "", email: "kim@example.com"), "K", "falls back to the email")
        XCTAssertEqual(profileInitial(name: "   ", email: nil), nil, "no letter: the avatar shows a glyph")
        XCTAssertEqual(profileInitial(name: nil, email: nil), nil)
        XCTAssertEqual(profileInitial(name: "🙂 Ann", email: nil), "A", "skips non-letters")
    }
}
