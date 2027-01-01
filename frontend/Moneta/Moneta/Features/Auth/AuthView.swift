import SwiftUI

@MainActor
@Observable
final class AuthViewModel {
    enum Mode { case signIn, register }
    /// idle → submitting → succeeded (only after the server accepted the
    /// credentials). A failure always returns to idle.
    enum Phase: Equatable { case idle, submitting, succeeded }

    var mode: Mode = .signIn
    var email = ""
    var password = ""
    var displayName = ""
    private(set) var phase: Phase = .idle
    var errorMessage: String?
    var fieldErrors: [String: String] = [:]

    /// How long the success state shows before entering the app.
    static let successHold: Duration = .milliseconds(400)

    var isSubmitting: Bool { phase == .submitting }
    var canSubmit: Bool { phase == .idle && !email.isEmpty && !password.isEmpty }

    /// The registration rule (unchanged): 8–128 characters.
    var passwordHasMinimumLength: Bool { password.count >= 8 }
    var passwordWithinMaximum: Bool { password.count <= 128 }

    /// Client-side checks mirroring the contract (email ≤254, password 8–128).
    func validate() -> Bool {
        fieldErrors = [:]
        let trimmed = email.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            fieldErrors["email"] = "Enter your email address."
        } else if !trimmed.contains("@") || trimmed.count < 3 || trimmed.count > 254 {
            fieldErrors["email"] = "Enter a valid email address, like name@example.com."
        }
        if mode == .register {
            if password.count < 8 { fieldErrors["password"] = "Use at least 8 characters." }
            if password.count > 128 { fieldErrors["password"] = "Use at most 128 characters." }
            if displayName.count > 100 { fieldErrors["display_name"] = "Use at most 100 characters." }
        } else if password.isEmpty {
            fieldErrors["password"] = "Enter your password."
        }
        return fieldErrors.isEmpty
    }

    /// Clears a field's message as soon as the user edits it.
    func edited(_ field: String) {
        if fieldErrors[field] != nil { fieldErrors[field] = nil }
        if errorMessage != nil { errorMessage = nil }
    }

    func switchMode() {
        mode = mode == .signIn ? .register : .signIn
        errorMessage = nil
        fieldErrors = [:]
    }

    /// Authenticates, shows the success state briefly, then signs in (which
    /// stores the tokens and switches to the app). Duplicate taps are ignored.
    func submit(session: SessionStore, hold: Duration = AuthViewModel.successHold) async {
        guard phase == .idle, validate() else { return }
        phase = .submitting
        errorMessage = nil
        let email = self.email.trimmingCharacters(in: .whitespaces).lowercased()
        do {
            let auth: AuthResponse
            switch mode {
            case .signIn:
                auth = try await session.authenticateLogin(email: email, password: password)
            case .register:
                auth = try await session.authenticateRegister(email: email, password: password,
                                                              displayName: displayName.trimmingCharacters(in: .whitespaces))
            }
            password = ""
            phase = .succeeded
            Haptics.success()
            // Even if this wait is cancelled, the user is signed in.
            try? await Task.sleep(for: hold)
            await session.signIn(with: auth)
        } catch let error as APIError {
            if case let .server(_, _, _, _, details) = error, !details.isEmpty {
                for d in details { fieldErrors[d.field] = d.message }
            }
            errorMessage = error.userMessage
            phase = .idle
            Haptics.error()
        } catch {
            errorMessage = error.userMessage
            phase = .idle
        }
    }
}

/// Login and Register: one screen, two modes sharing every component.
struct AuthView: View {
    @Environment(SessionStore.self) private var session
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var model = AuthViewModel()
    @State private var showServer = false
    @State private var showForgot = false
    @State private var showPassword = false
    @State private var appeared = false
    @FocusState private var focusedField: Field?

    enum Field: Hashable { case name, email, password }

    private var isRegister: Bool { model.mode == .register }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        header
                            .authAppear(0, appeared)
                            .padding(.top, 36)
                            .padding(.bottom, 32)
                        if let message = session.sessionEndedMessage {
                            ErrorBanner(message: message)
                                .padding(.bottom, 20)
                                .authAppear(1, appeared)
                        }
                        fields
                            .authAppear(1, appeared)
                        VStack(spacing: 14) {
                            if let error = model.errorMessage {
                                ErrorBanner(message: error)
                                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
                            }
                            submitButton.id("submit")
                        }
                        .padding(.top, 24)
                        .authAppear(2, appeared)
                        switchModeFooter
                            .padding(.top, 24)
                            .authAppear(3, appeared)
                    }
                    .frame(maxWidth: AuthMetrics.maxContentWidth)
                    .padding(.horizontal, AuthMetrics.horizontalPadding)
                    .padding(.bottom, 32)
                    .frame(maxWidth: .infinity)
                    .animation(Motion.standard, value: model.mode)
                    .animation(Motion.standard, value: model.errorMessage)
                }
                .scrollDismissesKeyboard(.interactively)
                .scrollBounceBehavior(.basedOnSize)
                // Keep the active field and the button above the keyboard.
                .onChange(of: focusedField) {
                    guard let field = focusedField else { return }
                    withAnimation(reduceMotion ? nil : Motion.standard) {
                        if field == .password {
                            proxy.scrollTo("submit", anchor: .bottom)
                        } else {
                            proxy.scrollTo(field, anchor: .bottom)
                        }
                    }
                }
            }
            .background(AuthBackground())
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showServer = true } label: {
                        Image(systemName: "server.rack").font(.subheadline).foregroundStyle(Theme.textSecondary)
                    }
                    .accessibilityLabel("Server settings")
                }
            }
            .toolbarBackground(.hidden, for: .navigationBar)
            .sheet(isPresented: $showServer) { ServerSettingsView() }
            .sheet(isPresented: $showForgot) { ForgotPasswordSheet() }
            .onSubmit(advance)
            .onAppear { appeared = true }
        }
    }

    // MARK: Header

    private var header: some View {
        VStack(spacing: 18) {
            MonetaMark(size: 60)
            VStack(spacing: 8) {
                Text(isRegister ? "Create your account" : "Welcome back")
                    .font(.system(.title, design: .rounded).weight(.bold))
                    .foregroundStyle(Theme.textPrimary)
                    .contentTransition(.opacity)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("auth.title")
                Text(isRegister
                     ? "Track M-Pesa, bank and cash in one place."
                     : "Sign in to Moneta to see where your money is.")
                    .font(.subheadline)
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                    .contentTransition(.opacity)
            }
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: Fields

    private var fields: some View {
        VStack(spacing: 18) {
            if isRegister {
                AuthField(label: "Name (optional)", symbol: "person", isFocused: focusedField == .name,
                          error: model.fieldErrors["display_name"]) {
                    TextField("", text: $model.displayName, prompt: Text("What should we call you?"))
                        .textContentType(.name)
                        .textInputAutocapitalization(.words)
                        .focused($focusedField, equals: .name)
                        .submitLabel(.next)
                        .accessibilityLabel("Name (optional)")
                        .onChange(of: model.displayName) { model.edited("display_name") }
                }
                .id(Field.name)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
            }
            AuthField(label: "Email", symbol: "envelope", isFocused: focusedField == .email,
                      error: model.fieldErrors["email"]) {
                TextField("", text: $model.email, prompt: Text(verbatim: "name@example.com"))
                    .textContentType(.emailAddress)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focusedField, equals: .email)
                    .submitLabel(.next)
                    .accessibilityLabel("Email")
                    .onChange(of: model.email) { model.edited("email") }
            }
            .id(Field.email)
            VStack(alignment: .leading, spacing: 10) {
                // In Register, a length problem is shown by the requirement
                // row (flagged), not repeated as a second message.
                AuthField(label: "Password", symbol: "lock", isFocused: focusedField == .password,
                          error: model.fieldErrors["password"],
                          showsMessage: !(isRegister && !model.passwordHasMinimumLength)) {
                    passwordInput
                } trailing: {
                    PasswordVisibilityToggle(isVisible: $showPassword) { focusedField = .password }
                }
                if isRegister {
                    PasswordRequirementRow(text: "At least 8 characters", isMet: model.passwordHasMinimumLength,
                                           isFlagged: model.fieldErrors["password"] != nil)
                        .padding(.leading, 2)
                        .transition(.opacity)
                } else {
                    HStack {
                        Spacer()
                        Button("Forgot password?") { showForgot = true }
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(Theme.accent)
                    }
                    .transition(.opacity)
                }
            }
            .id(Field.password)
        }
    }

    /// SecureField and TextField swap in place (same frame), keeping focus.
    private var passwordInput: some View {
        // `.password` (not `.newPassword`) in both modes: `.newPassword`
        // triggers iOS's "Automatic Strong Password" cover, which is unusable
        // without an associated web domain to save the password to. Restore
        // `.newPassword` for registration once Associated Domains exist.
        ZStack {
            if showPassword {
                TextField("", text: $model.password, prompt: Text(isRegister ? "At least 8 characters" : "Your password"))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .transition(.opacity)
            } else {
                SecureField("", text: $model.password, prompt: Text(isRegister ? "At least 8 characters" : "Your password"))
                    .transition(.opacity)
            }
        }
        .textContentType(.password)
        .focused($focusedField, equals: .password)
        .submitLabel(.go)
        .accessibilityLabel("Password")
        .onChange(of: model.password) { model.edited("password") }
    }

    // MARK: Button and footer

    private var submitButton: some View {
        AuthSubmitButton(
            title: isRegister ? "Create account" : "Sign in",
            loadingTitle: isRegister ? "Creating account…" : "Signing in…",
            successTitle: isRegister ? "Account created" : "Signed in",
            phase: { switch model.phase {
                case .idle: return .idle
                case .submitting: return .loading
                case .succeeded: return .success
            } }(),
            isEnabled: model.canSubmit
        ) {
            submit()
        }
    }

    private var switchModeFooter: some View {
        HStack(spacing: 4) {
            Text(isRegister ? "Already have an account?" : "New to Moneta?")
                .foregroundStyle(Theme.textSecondary)
            Button(isRegister ? "Sign in" : "Create an account") {
                focusedField = nil
                showPassword = false
                withAnimation(reduceMotion ? .easeInOut(duration: 0.15) : Motion.standard) { model.switchMode() }
            }
            .fontWeight(.semibold)
            .foregroundStyle(Theme.accent)
            .disabled(model.phase != .idle)
        }
        .font(.subheadline)
        .frame(maxWidth: .infinity)
    }

    // MARK: Actions

    private func advance() {
        switch focusedField {
        case .name: focusedField = .email
        case .email: focusedField = .password
        default: submit()
        }
    }

    private func submit() {
        guard model.phase == .idle else { return }
        focusedField = nil
        Task {
            await model.submit(session: session)
            // Move focus to the first invalid field.
            if model.phase == .idle {
                if model.fieldErrors["email"] != nil { focusedField = .email }
                else if model.fieldErrors["password"] != nil { focusedField = .password }
                else if model.fieldErrors["display_name"] != nil { focusedField = .name }
            }
        }
    }
}

struct ServerSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var address = ServerConfig.baseURLString
    @State private var status: String?
    @State private var checking = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("http://192.168.1.20:8090", text: $address)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("API server")
                } footer: {
                    Text("Simulator: http://127.0.0.1:8090. iPhone: your Mac's LAN address, e.g. http://192.168.1.20:8090 (start the API with HTTP_ADDR=0.0.0.0:8090).")
                }
                Section {
                    Button { Task { await check() } } label: {
                        HStack {
                            Text("Test connection")
                            Spacer()
                            if checking { ProgressView() }
                        }
                    }
                    if let status { Text(status).font(.footnote).foregroundStyle(.secondary) }
                    Button("Reset to default") { address = ServerConfig.defaultURL }
                }
            }
            .navigationTitle("Server")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if let normalized = ServerConfig.normalize(address) {
                            ServerConfig.baseURLString = normalized
                            dismiss()
                        } else {
                            status = "Enter an address like http://192.168.1.20:8090"
                        }
                    }
                }
            }
        }
    }

    private func check() async {
        guard let normalized = ServerConfig.normalize(address), let url = URL(string: normalized + "/readyz") else {
            status = "Invalid address."
            return
        }
        checking = true
        defer { checking = false }
        do {
            let (_, response) = try await URLSession.shared.data(from: url)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            status = code == 200 ? "Connected. The server is ready." : "Server responded with \(code)."
        } catch {
            status = "Couldn't connect: \(error.localizedDescription)"
        }
    }
}

#Preview { AuthView().environment(SessionStore(client: APIClient(tokenStore: InMemoryTokenStore()))) }
