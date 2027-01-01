import Foundation
import Observation
import UIKit

/// Owns the signed-in state. Views switch between auth and the main app on `state`.
@MainActor
@Observable
final class SessionStore {
    enum State: Equatable {
        case restoring
        case signedOut
        case signedIn
    }

    private(set) var state: State = .restoring
    private(set) var user: User?
    /// Set when the server ended the session (e.g. refresh token expired or revoked).
    var sessionEndedMessage: String?

    let api: MonetaAPI
    private let client: APIClient

    init(client: APIClient) {
        self.client = client
        self.api = MonetaAPI(client: client)
    }

    /// Wires the client's sign-out callback and restores a saved session.
    func start() async {
        await client.setUnauthenticatedHandler { [weak self] in
            await self?.handleUnauthenticated()
        }
        guard await client.hasTokens else {
            state = .signedOut
            return
        }
        state = .signedIn
        await refreshUser()
    }

    func refreshUser() async {
        do {
            user = try await api.me()
        } catch {
            // Network errors keep the session; views show their own errors.
        }
    }

    func register(email: String, password: String, displayName: String) async throws {
        await signIn(with: try await authenticateRegister(email: email, password: password, displayName: displayName))
    }

    func login(email: String, password: String) async throws {
        await signIn(with: try await authenticateLogin(email: email, password: password))
    }

    /// Calls the register endpoint without signing in yet, so the auth screen
    /// can show its success state first; pass the result to `signIn(with:)`.
    /// The response (and its tokens) stays in memory only until then; it is
    /// never logged or persisted anywhere else.
    func authenticateRegister(email: String, password: String, displayName: String) async throws -> AuthResponse {
        let request = RegisterRequest(email: email, password: password,
                                      displayName: displayName.isEmpty ? nil : displayName,
                                      deviceName: Self.deviceName, installationId: InstallationID.current())
        return try await api.register(request)
    }

    /// Calls the login endpoint without signing in yet (see `authenticateRegister`).
    func authenticateLogin(email: String, password: String) async throws -> AuthResponse {
        let request = LoginRequest(email: email, password: password,
                                   deviceName: Self.deviceName, installationId: InstallationID.current())
        return try await api.login(request)
    }

    /// Stores the tokens (Keychain in the app) and switches to the main app.
    func signIn(with auth: AuthResponse) async {
        await client.storeTokens(from: auth)
        user = auth.user
        sessionEndedMessage = nil
        state = .signedIn
    }

    func updateUser(_ user: User) { self.user = user }

    /// Revokes the session on the server (best effort) and clears local tokens.
    func logout() async {
        try? await api.logout()
        await client.clearTokens()
        user = nil
        state = .signedOut
    }

    private func handleUnauthenticated() {
        guard state == .signedIn else { return }
        user = nil
        sessionEndedMessage = "Your session has ended. Please sign in again."
        state = .signedOut
    }

    static var deviceName: String {
        String(UIDevice.current.name.prefix(100))
    }
}

/// Keeps one Idempotency-Key per logical submission: retrying the same payload
/// reuses the key (so the server returns the original result instead of
/// posting twice); changing the payload starts a new action.
struct IdempotencyKeys<Payload: Equatable> {
    private var last: (payload: Payload, key: String)?

    mutating func key(for payload: Payload) -> String {
        if let last, last.payload == payload { return last.key }
        let key = UUID().uuidString.lowercased()
        last = (payload, key)
        return key
    }

    mutating func reset() { last = nil }
}

extension SessionStore {
    /// The signed-in user's base currency, for amounts not yet tied to an account.
    var baseCurrency: String { user?.baseCurrency ?? MoneyFormatter.fallbackCurrency }
}
