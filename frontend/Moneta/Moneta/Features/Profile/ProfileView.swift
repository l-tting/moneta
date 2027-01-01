import SwiftUI
import UIKit

/// Navigation value for the Profile screen (opened from Home's header).
struct ProfileRoute: Hashable {}

/// The avatar letter: the first letter of the user's name, uppercased;
/// else of their email; nil when neither has one (the avatar then shows a
/// person glyph).
func profileInitial(name: String?, email: String?) -> String? {
    for source in [name, email] {
        if let ch = source?.trimmingCharacters(in: .whitespacesAndNewlines).first(where: { $0.isLetter || $0.isNumber }) {
            return String(ch).uppercased()
        }
    }
    return nil
}

/// Profile: who is signed in, then Edit Profile and Change Password, then
/// the existing settings (categories, devices, sign out). Pushed from Home.
struct ProfileView: View {
    @Environment(SessionStore.self) private var session
    @State private var confirmSignOut = false
    @State private var signingOut = false

    var body: some View {
        List {
            Section {
                VStack(spacing: 10) {
                    ProfileAvatar(name: session.user?.displayName, email: session.user?.email, size: 84)
                    Text(displayName).font(.title2.weight(.semibold))
                    if let email = session.user?.email {
                        Text(email).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .listRowBackground(Color.clear)
            }
            Section {
                NavigationLink { EditProfileView() } label: { Label("Edit Profile", systemImage: "person.text.rectangle") }
                NavigationLink { ChangePasswordView() } label: { Label("Change Password", systemImage: "key") }
            }
            .disabled(session.user == nil)
            Section("Money") {
                NavigationLink { CategoriesView() } label: { Label("Categories", systemImage: "square.grid.2x2") }
                LabeledContent("Currency", value: session.baseCurrency)
            }
            Section("Security") {
                NavigationLink { SessionsView() } label: { Label("Signed-in devices", systemImage: "iphone") }
            }
            Section("App") {
                LabeledContent("Server", value: ServerConfig.baseURLString)
                LabeledContent("Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")
            }
            Section {
                Button(role: .destructive) { confirmSignOut = true } label: {
                    HStack {
                        Text("Sign out")
                        if signingOut { Spacer(); ProgressView() }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Profile")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await session.refreshUser() }
        .task { await session.refreshUser() }
        .confirmationDialog("Sign out of Moneta?", isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("Sign out", role: .destructive) {
                Task {
                    signingOut = true
                    await session.logout()
                    signingOut = false
                }
            }
        }
    }

    private var displayName: String {
        let name = session.user?.displayName ?? ""
        return name.isEmpty ? "Moneta user" : name
    }
}

// MARK: - Edit Profile

@MainActor
@Observable
final class EditProfileViewModel {
    let original: User
    var name: String
    var timezone: String
    var isSaving = false
    var errorMessage: String?
    var nameError: String?

    init(user: User) {
        original = user
        name = user.displayName
        timezone = user.timezone
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    var hasChanges: Bool { trimmedName != original.displayName || timezone != original.timezone }

    /// Same limits as the server: a name of 1–100 characters; a known time zone.
    func validate() -> Bool {
        nameError = nil
        if trimmedName.isEmpty { nameError = "Enter your name." }
        else if trimmedName.count > 100 { nameError = "Use at most 100 characters." }
        if TimeZone(identifier: timezone) == nil { errorMessage = "Choose a valid time zone." }
        return nameError == nil && TimeZone(identifier: timezone) != nil
    }

    /// Only changed fields are sent, with the version read (optimistic concurrency).
    func makeRequest() -> UpdateMeRequest? {
        guard validate() else { return nil }
        return UpdateMeRequest(displayName: trimmedName != original.displayName ? trimmedName : nil,
                               timezone: timezone != original.timezone ? timezone : nil,
                               version: original.version)
    }

    func save(session: SessionStore) async -> Bool {
        errorMessage = nil
        guard !isSaving, hasChanges, let request = makeRequest() else { return false }
        isSaving = true
        defer { isSaving = false }
        do {
            session.updateUser(try await session.api.updateMe(request))
            Haptics.success()
            return true
        } catch {
            if case let .server(_, _, _, _, details)? = error as? APIError {
                for d in details where d.field == "display_name" { nameError = d.message }
            }
            errorMessage = error.userMessage
            if (error as? APIError)?.code == "version_conflict" { await session.refreshUser() }
            Haptics.error()
            return false
        }
    }
}

struct EditProfileView: View {
    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var model: EditProfileViewModel?

    var body: some View {
        Group {
            if let model { form(model) } else { ProgressView() }
        }
        .navigationTitle("Edit Profile")
        .navigationBarTitleDisplayMode(.inline)
        .background(Theme.background)
        .onAppear { if model == nil, let user = session.user { model = EditProfileViewModel(user: user) } }
    }

    private func form(_ model: EditProfileViewModel) -> some View {
        @Bindable var model = model
        return ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                FormGroup {
                    FormTextRow(label: "Name", placeholder: "Your name", text: $model.name,
                                error: model.nameError, capitalization: .words)
                    FormDivider()
                    NavigationLink {
                        TimeZonePicker(selection: $model.timezone)
                    } label: {
                        FormRow(label: "Time zone") {
                            Text(model.timezone.replacingOccurrences(of: "_", with: " ")).foregroundStyle(.secondary)
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                    }
                    .buttonStyle(.plain)
                }
                FormGroup(footer: "Changing your email isn't available yet: the server doesn't support email changes or verification.") {
                    FormRow(label: "Email") {
                        Text(model.original.email ?? "None").foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                if let message = model.errorMessage { ErrorBanner(message: message) }
            }
            .padding(16)
        }
        .safeAreaInset(edge: .bottom) {
            SubmitBar(title: "Save changes", isSubmitting: model.isSaving, isEnabled: model.hasChanges,
                      hint: "Nothing has changed.") {
                Task { if await model.save(session: session) { dismiss() } }
            }
        }
    }
}

/// Searchable list of time zones.
struct TimeZonePicker: View {
    @Binding var selection: String
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var zones: [String] {
        let all = TimeZone.knownTimeZoneIdentifiers.sorted()
        guard !query.isEmpty else { return all }
        return all.filter { $0.localizedCaseInsensitiveContains(query.replacingOccurrences(of: " ", with: "_")) }
    }

    var body: some View {
        List(zones, id: \.self) { zone in
            Button {
                selection = zone
                dismiss()
            } label: {
                HStack {
                    Text(zone.replacingOccurrences(of: "_", with: " ")).foregroundStyle(.primary)
                    Spacer()
                    if zone == selection { Image(systemName: "checkmark").foregroundStyle(Theme.accent) }
                }
            }
        }
        .listStyle(.plain)
        .searchable(text: $query, prompt: "Search, e.g. Nairobi")
        .navigationTitle("Time zone")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Change Password

@MainActor
@Observable
final class ChangePasswordViewModel {
    /// The server has no password-change endpoint yet (see report); the
    /// form validates but can't submit until it does.
    static let isSupportedByServer = false

    var current = ""
    var new = ""
    var confirm = ""

    /// Same rules as registration on the server (8–128 characters).
    var newError: String? {
        if new.isEmpty { return nil }
        if new.count < 8 { return "Use at least 8 characters." }
        if new.count > 128 { return "Use at most 128 characters." }
        if !current.isEmpty && new == current { return "Choose a password different from your current one." }
        return nil
    }

    var confirmError: String? {
        if confirm.isEmpty || new.isEmpty { return nil }
        return confirm == new ? nil : "The passwords don't match."
    }

    var isValid: Bool {
        !current.isEmpty && !new.isEmpty && !confirm.isEmpty && newError == nil && confirmError == nil
    }

    var canSubmit: Bool { isValid && Self.isSupportedByServer }

    /// Passwords live only in memory while the screen is open.
    func clear() { current = ""; new = ""; confirm = "" }
}

struct ChangePasswordView: View {
    @State private var model = ChangePasswordViewModel()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if !ChangePasswordViewModel.isSupportedByServer {
                    Label("Password changes aren't available yet. The Moneta server doesn't have a password-change service, so nothing can be saved here for now.",
                          systemImage: "info.circle")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
                }
                FormGroup {
                    PasswordRow(label: "Current", text: $model.current, contentType: .password)
                }
                FormGroup(footer: "At least 8 characters.") {
                    PasswordRow(label: "New", text: $model.new, contentType: .newPassword, error: model.newError)
                    FormDivider()
                    PasswordRow(label: "Confirm", text: $model.confirm, contentType: .newPassword, error: model.confirmError)
                }
            }
            .padding(16)
        }
        .background(Theme.background)
        .navigationTitle("Change Password")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            SubmitBar(title: "Change password", isSubmitting: false, isEnabled: model.canSubmit,
                      hint: ChangePasswordViewModel.isSupportedByServer ? "Fill in all three fields." : "Not available yet.") {}
        }
        .onDisappear { model.clear() }
    }
}

/// A masked password field with a show/hide control.
struct PasswordRow: View {
    let label: String
    @Binding var text: String
    var contentType: UITextContentType = .password
    var error: String?
    @State private var visible = false

    var body: some View {
        FormRow(label: label, error: error) {
            Group {
                if visible {
                    TextField("Required", text: $text)
                } else {
                    SecureField("Required", text: $text)
                }
            }
            .textContentType(contentType)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .multilineTextAlignment(.trailing)
            Button { visible.toggle() } label: {
                Image(systemName: visible ? "eye.slash" : "eye").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(visible ? "Hide \(label.lowercased()) password" : "Show \(label.lowercased()) password")
        }
    }
}

// MARK: - Notifications panel

/// Delivered notifications (payment reminders), newest first; unread ones
/// are marked; tapping or swiping marks one read.
struct NotificationsPanel: View {
    @Environment(AppData.self) private var data
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let inbox = data.inbox
        NavigationStack {
            Group {
                if inbox.items.isEmpty {
                    EmptyStateView(style: .featured, symbol: "bell", title: "No notifications",
                                   message: "Payment reminders for your recurring expenses will appear here.")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        Section {
                            ForEach(inbox.items) { item in
                                Button { inbox.markRead(item) } label: { row(item, read: inbox.isRead(item)) }
                                    .buttonStyle(.plain)
                                    .swipeActions {
                                        if !inbox.isRead(item) {
                                            Button("Mark read") { inbox.markRead(item) }.tint(Theme.accent)
                                        }
                                    }
                            }
                        } footer: {
                            Text("Reminders this iPhone has shown. Ones you clear in Notification Centre leave this list.")
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .background(Theme.background)
            .navigationTitle("Notifications")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                if inbox.unreadCount > 0 {
                    ToolbarItem(placement: .confirmationAction) { Button("Mark all read") { inbox.markAllRead() } }
                }
            }
            .task { await inbox.refresh() }
            .refreshable { await inbox.refresh() }
        }
    }

    private func row(_ item: InboxNotification, read: Bool) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Circle()
                .fill(read ? Color.clear : Theme.accent)
                .frame(width: 8, height: 8)
                .padding(.top, 6)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline) {
                    Text(item.title).font(.subheadline.weight(read ? .regular : .semibold)).foregroundStyle(.primary)
                    Spacer()
                    Text(item.date.formatted(.relative(presentation: .named)))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text(item.body).font(.subheadline).foregroundStyle(read ? .secondary : .primary).lineLimit(2)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityValue(read ? "Read" : "Unread")
    }
}

struct SessionsView: View {
    @Environment(SessionStore.self) private var session
    @State private var sessions: [SessionInfo] = []
    @State private var loading = true
    @State private var errorMessage: String?

    var body: some View {
        List {
            if let errorMessage { ErrorBanner(message: errorMessage).listRowBackground(Color.clear) }
            if loading && sessions.isEmpty { ForEach(0..<2, id: \.self) { _ in SkeletonRow() } }
            ForEach(sessions) { s in
                HStack(spacing: 12) {
                    IconBadge(symbol: "iphone", size: 36)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(s.deviceName.isEmpty ? "Unknown device" : s.deviceName).font(.body.weight(.medium))
                            if s.current {
                                Text("This device").font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(Theme.accent.opacity(0.15), in: Capsule())
                            }
                        }
                        Text("Last active \(s.lastUsedAt.formatted(.relative(presentation: .named)))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .swipeActions {
                    if !s.current {
                        Button("Sign out", role: .destructive) { Task { await revoke(s) } }
                    }
                }
            }
        }
        .navigationTitle("Signed-in devices")
        .refreshable { await load() }
        .task { await load() }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            sessions = try await session.api.sessions()
            errorMessage = nil
        } catch {
            errorMessage = error.userMessage
        }
    }

    private func revoke(_ s: SessionInfo) async {
        do {
            try await session.api.revokeSession(s.id)
            Haptics.success()
            await load()
        } catch {
            errorMessage = error.userMessage
        }
    }
}
