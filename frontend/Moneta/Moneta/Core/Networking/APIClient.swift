import Foundation

struct Endpoint: Sendable {
    var method: String
    var path: String
    var query: [URLQueryItem] = []
    var body: Data?
    var requiresAuth = true
    /// Sent as `Idempotency-Key`. Callers generate it once per user action and
    /// reuse it on retries of that same action.
    var idempotencyKey: String?
}

/// Where the API lives. Stored in UserDefaults so a physical iPhone can point at
/// the Mac's LAN address.
enum ServerConfig {
    static let defaultsKey = "apiBaseURL"
    static let defaultURL = "http://127.0.0.1:8090"

    static var baseURLString: String {
        get { UserDefaults.standard.string(forKey: defaultsKey) ?? defaultURL }
        set { UserDefaults.standard.set(newValue, forKey: defaultsKey) }
    }

    static var baseURL: URL { URL(string: baseURLString) ?? URL(string: defaultURL)! }

    /// Accepts "192.168.1.20:8090" or a full URL; returns nil if unusable.
    static func normalize(_ input: String) -> String? {
        var s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if !s.contains("://") { s = "http://" + s }
        while s.hasSuffix("/") { s.removeLast() }
        guard let url = URL(string: s), let scheme = url.scheme, ["http", "https"].contains(scheme),
              url.host != nil else { return nil }
        return s
    }
}

/// HTTP client for the Moneta API. An actor so token refresh is single-flight:
/// concurrent requests that hit 401 share one refresh call.
actor APIClient {
    private let session: URLSession
    let tokenStore: TokenStore
    private let baseURL: @Sendable () -> URL
    private let decoder = JSONCoding.makeDecoder()
    private let encoder = JSONCoding.makeEncoder()
    private var refreshTask: Task<AuthTokens, Error>?
    private var onUnauthenticated: (@Sendable () async -> Void)?

    init(session: URLSession = .shared,
         tokenStore: TokenStore,
         baseURL: @escaping @Sendable () -> URL = { ServerConfig.baseURL }) {
        self.session = session
        self.tokenStore = tokenStore
        self.baseURL = baseURL
    }

    /// Called once when the session can't be recovered (refresh rejected).
    func setUnauthenticatedHandler(_ handler: @escaping @Sendable () async -> Void) {
        onUnauthenticated = handler
    }

    nonisolated func encode<T: Encodable>(_ value: T) throws -> Data {
        try JSONCoding.makeEncoder().encode(value)
    }

    var hasTokens: Bool { tokenStore.load() != nil }

    func storeTokens(from auth: AuthResponse) {
        tokenStore.save(AuthTokens(accessToken: auth.accessToken,
                                   accessTokenExpiresAt: auth.accessTokenExpiresAt,
                                   refreshToken: auth.refreshToken,
                                   refreshTokenExpiresAt: auth.refreshTokenExpiresAt))
    }

    func clearTokens() { tokenStore.clear() }

    // MARK: Sending

    func send<T: Decodable>(_ endpoint: Endpoint, as type: T.Type = T.self) async throws -> T {
        let data = try await sendRaw(endpoint)
        if T.self == EmptyResponse.self { return EmptyResponse() as! T }
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw APIError.decoding(String(describing: error))
        }
    }

    func sendNoContent(_ endpoint: Endpoint) async throws {
        _ = try await sendRaw(endpoint)
    }

    private func sendRaw(_ endpoint: Endpoint) async throws -> Data {
        var token: String?
        if endpoint.requiresAuth {
            guard let stored = tokenStore.load() else {
                await signOutLocally()
                throw APIError.unauthenticated
            }
            token = stored.accessToken
        }

        var (data, response) = try await perform(endpoint, accessToken: token)
        if response.statusCode == 401 && endpoint.requiresAuth {
            let fresh = try await refreshedTokens(afterRejected: token)
            (data, response) = try await perform(endpoint, accessToken: fresh.accessToken)
            if response.statusCode == 401 {
                await signOutLocally()
                throw APIError.unauthenticated
            }
        }
        try check(data, response)
        return data
    }

    private func perform(_ endpoint: Endpoint, accessToken: String?) async throws -> (Data, HTTPURLResponse) {
        let request = try makeRequest(endpoint, accessToken: accessToken)
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw APIError.transport("Not an HTTP response") }
            return (data, http)
        } catch let error as APIError {
            throw error
        } catch {
            throw APIError.transport(error.localizedDescription)
        }
    }

    func makeRequest(_ endpoint: Endpoint, accessToken: String?) throws -> URLRequest {
        var base = baseURL().absoluteString
        while base.hasSuffix("/") { base.removeLast() }
        guard var components = URLComponents(string: base + endpoint.path) else {
            throw APIError.transport("Invalid server address")
        }
        if !endpoint.query.isEmpty { components.queryItems = endpoint.query }
        guard let url = components.url else { throw APIError.transport("Invalid server address") }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = endpoint.method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let body = endpoint.body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let accessToken { request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization") }
        if let key = endpoint.idempotencyKey { request.setValue(key, forHTTPHeaderField: "Idempotency-Key") }
        return request
    }

    private func check(_ data: Data, _ response: HTTPURLResponse) throws {
        guard !(200..<300).contains(response.statusCode) else { return }
        if let envelope = try? decoder.decode(ErrorEnvelope.self, from: data) {
            throw APIError.server(status: response.statusCode, code: envelope.error.code,
                                  message: envelope.error.message, requestId: envelope.error.requestId,
                                  details: envelope.error.details ?? [])
        }
        throw APIError.http(status: response.statusCode)
    }

    // MARK: Refresh

    /// Returns usable tokens after `rejected` got a 401: tokens another request
    /// already refreshed, the in-flight refresh, or a new refresh.
    private func refreshedTokens(afterRejected rejected: String?) async throws -> AuthTokens {
        if let current = tokenStore.load(), current.accessToken != rejected { return current }
        if let task = refreshTask { return try await task.value }

        let task = Task { try await self.performRefresh() }
        refreshTask = task
        defer { refreshTask = nil }
        do {
            return try await task.value
        } catch let error as APIError {
            if case .transport = error { throw error }
            await signOutLocally()
            throw APIError.unauthenticated
        }
    }

    private func performRefresh() async throws -> AuthTokens {
        guard let refreshToken = tokenStore.load()?.refreshToken else { throw APIError.unauthenticated }
        let body = try encoder.encode(RefreshRequest(refreshToken: refreshToken))
        let endpoint = Endpoint(method: "POST", path: "/api/v1/auth/refresh", body: body, requiresAuth: false)
        let (data, response) = try await perform(endpoint, accessToken: nil)
        try check(data, response)
        let auth: AuthResponse
        do { auth = try decoder.decode(AuthResponse.self, from: data) } catch {
            throw APIError.decoding(String(describing: error))
        }
        storeTokens(from: auth)
        return tokenStore.load()!
    }

    private func signOutLocally() async {
        tokenStore.clear()
        await onUnauthenticated?()
    }
}
