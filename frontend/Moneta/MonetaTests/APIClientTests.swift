import XCTest
@testable import Moneta

/// Intercepts URLSession requests in tests.
final class StubURLProtocol: URLProtocol {
    typealias Handler = (URLRequest) throws -> (Int, String)
    nonisolated(unsafe) static var handler: Handler?
    nonisolated(unsafe) static var requests: [URLRequest] = []
    private static let lock = NSLock()

    static func reset(_ handler: @escaping Handler) {
        lock.lock(); defer { lock.unlock() }
        self.handler = handler
        requests = []
    }

    static var recorded: [URLRequest] { lock.lock(); defer { lock.unlock() }; return requests }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.requests.append(request)
        let handler = Self.handler
        Self.lock.unlock()
        do {
            guard let handler else { throw URLError(.badServerResponse) }
            let (status, body) = try handler(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class SignOutFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

final class APIClientTests: XCTestCase {
    private var store: InMemoryTokenStore!
    private var client: APIClient!
    private var api: MonetaAPI!
    private let signedOut = SignOutFlag()

    override func setUp() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        store = InMemoryTokenStore(AuthTokens(accessToken: "access-0", accessTokenExpiresAt: Date(),
                                              refreshToken: "refresh-0", refreshTokenExpiresAt: Date().addingTimeInterval(3600)))
        client = APIClient(session: URLSession(configuration: config), tokenStore: store,
                           baseURL: { URL(string: "http://test.local")! })
        let flag = signedOut
        await client.setUnauthenticatedHandler { flag.set() }
        api = MonetaAPI(client: client)
    }

    private static func body(_ request: URLRequest) -> String {
        if let data = request.httpBody { return String(decoding: data, as: UTF8.self) }
        guard let stream = request.httpBodyStream else { return "" }
        stream.open(); defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let n = stream.read(&buffer, maxLength: buffer.count)
            if n <= 0 { break }
            data.append(buffer, count: n)
        }
        return String(decoding: data, as: UTF8.self)
    }

    func testMapsErrorEnvelope() async {
        StubURLProtocol.reset { _ in
            (409, #"{"error":{"code":"account_not_empty","message":"Balance is not zero.","request_id":"req-1"}}"#)
        }
        do {
            _ = try await api.archiveAccount(UUID(), version: 1)
            XCTFail("expected error")
        } catch let error as APIError {
            XCTAssertEqual(error.code, "account_not_empty")
            XCTAssertEqual(error.status, 409)
            XCTAssertEqual(error.requestId, "req-1")
            XCTAssertNotNil(error.errorDescription)
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testRefreshesOnceOn401ThenRetries() async throws {
        StubURLProtocol.reset { request in
            switch (request.url!.path, request.value(forHTTPHeaderField: "Authorization")) {
            case ("/api/v1/auth/refresh", _):
                XCTAssertTrue(Self.body(request).contains("\"refresh_token\":\"refresh-0\""))
                return (200, Samples.auth(access: "access-1", refresh: "refresh-1"))
            case ("/api/v1/me", "Bearer access-0"):
                return (401, #"{"error":{"code":"unauthorized","message":"expired"}}"#)
            case ("/api/v1/me", "Bearer access-1"):
                return (200, Samples.user)
            default:
                return (500, "{}")
            }
        }
        let user = try await api.me()
        XCTAssertEqual(user.displayName, "Amina")
        XCTAssertEqual(store.load()?.accessToken, "access-1")
        XCTAssertEqual(store.load()?.refreshToken, "refresh-1")
        XCTAssertEqual(StubURLProtocol.recorded.map(\.url!.path), ["/api/v1/me", "/api/v1/auth/refresh", "/api/v1/me"])
        XCTAssertFalse(signedOut.isSet)
    }

    func testConcurrent401sShareOneRefresh() async throws {
        StubURLProtocol.reset { request in
            switch (request.url!.path, request.value(forHTTPHeaderField: "Authorization")) {
            case ("/api/v1/auth/refresh", _):
                Thread.sleep(forTimeInterval: 0.1)
                return (200, Samples.auth(access: "access-1", refresh: "refresh-1"))
            case ("/api/v1/me", "Bearer access-1"):
                return (200, Samples.user)
            default:
                return (401, #"{"error":{"code":"unauthorized","message":"expired"}}"#)
            }
        }
        async let a = api.me()
        async let b = api.me()
        async let c = api.me()
        _ = try await (a, b, c)
        let refreshes = StubURLProtocol.recorded.filter { $0.url!.path == "/api/v1/auth/refresh" }
        XCTAssertEqual(refreshes.count, 1, "refresh must be single-flight")
    }

    func testRefreshFailureSignsOut() async {
        StubURLProtocol.reset { request in
            if request.url!.path == "/api/v1/auth/refresh" {
                return (401, #"{"error":{"code":"invalid_refresh_token","message":"reused"}}"#)
            }
            return (401, #"{"error":{"code":"unauthorized","message":"expired"}}"#)
        }
        do {
            _ = try await api.me()
            XCTFail("expected unauthenticated")
        } catch {
            XCTAssertEqual(error as? APIError, .unauthenticated)
        }
        XCTAssertNil(store.load(), "tokens are cleared")
        XCTAssertTrue(signedOut.isSet, "the app is told to show sign-in")
    }

    func testTransportFailureDuringRefreshKeepsSession() async {
        StubURLProtocol.reset { request in
            if request.url!.path == "/api/v1/auth/refresh" { throw URLError(.notConnectedToInternet) }
            return (401, #"{"error":{"code":"unauthorized","message":"expired"}}"#)
        }
        do {
            _ = try await api.me()
            XCTFail("expected transport error")
        } catch let error as APIError {
            if case .transport = error {} else { XCTFail("got \(error)") }
        } catch {
            XCTFail("unexpected \(error)")
        }
        XCTAssertNotNil(store.load(), "a network blip must not sign the user out")
        XCTAssertFalse(signedOut.isSet)
    }

    func testCreateTransactionSendsIdempotencyKeyAndBearer() async throws {
        StubURLProtocol.reset { _ in (201, Samples.expense) }
        let request = CreateTransactionRequest(type: .expense, amount: 150_000, accountId: UUID(), categoryId: UUID())
        let t = try await api.createTransaction(request, idempotencyKey: "key-123")
        XCTAssertEqual(t.amount, 150_000)
        let sent = try XCTUnwrap(StubURLProtocol.recorded.first)
        XCTAssertEqual(sent.httpMethod, "POST")
        XCTAssertEqual(sent.url?.path, "/api/v1/transactions")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "Idempotency-Key"), "key-123")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "Authorization"), "Bearer access-0")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let body = Self.body(sent)
        XCTAssertTrue(body.contains("\"amount\":150000"))
        XCTAssertTrue(body.contains("\"type\":\"expense\""))
    }

    func testPublicEndpointsSendNoBearer() async throws {
        StubURLProtocol.reset { _ in (200, Samples.auth()) }
        _ = try await api.login(LoginRequest(email: "a@b.co", password: "secret123"))
        let sent = try XCTUnwrap(StubURLProtocol.recorded.first)
        XCTAssertNil(sent.value(forHTTPHeaderField: "Authorization"))
    }

    func testListQueryItems() async throws {
        StubURLProtocol.reset { _ in (200, #"{"transactions":[],"next_cursor":null}"#) }
        var filter = TransactionFilter()
        filter.type = .transfer
        filter.query = "  rent "
        filter.from = LocalDate(year: 2026, month: 12, day: 1)
        let page = try await api.transactions(filter: filter, limit: 20, cursor: "abc")
        XCTAssertTrue(page.transactions.isEmpty)
        let url = try XCTUnwrap(StubURLProtocol.recorded.first?.url)
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let dict = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(dict, ["type": "transfer", "q": "rent", "from": "2026-12-01", "limit": "20", "cursor": "abc"])
    }

    func testServerConfigNormalize() {
        XCTAssertEqual(ServerConfig.normalize("192.168.1.20:8090"), "http://192.168.1.20:8090")
        XCTAssertEqual(ServerConfig.normalize("https://api.example.com/"), "https://api.example.com")
        XCTAssertNil(ServerConfig.normalize(""))
        XCTAssertNil(ServerConfig.normalize("ftp://x"))
    }
}
