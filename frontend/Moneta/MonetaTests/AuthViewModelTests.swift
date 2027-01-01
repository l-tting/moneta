import XCTest
@testable import Moneta

/// Login/Register view model: validation, duplicate-submit guard, the
/// success state (shown only after the server accepts, before tokens are
/// stored) and failures (never a success state, no tokens).
@MainActor
final class AuthViewModelTests: XCTestCase {
    private var store: InMemoryTokenStore!
    private var session: SessionStore!

    override func setUp() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        store = InMemoryTokenStore()
        let client = APIClient(session: URLSession(configuration: config), tokenStore: store,
                               baseURL: { URL(string: "http://test.local")! })
        session = SessionStore(client: client)
    }

    private func filled(_ mode: AuthViewModel.Mode, password: String = "correct horse") -> AuthViewModel {
        let m = AuthViewModel()
        m.mode = mode
        m.email = " Amina@Example.com "
        m.password = password
        return m
    }

    func testValidationMessages() {
        let m = AuthViewModel()
        XCTAssertFalse(m.validate())
        XCTAssertEqual(m.fieldErrors["email"], "Enter your email address.")
        XCTAssertEqual(m.fieldErrors["password"], "Enter your password.")
        m.email = "amina"
        XCTAssertFalse(m.validate())
        XCTAssertEqual(m.fieldErrors["email"], "Enter a valid email address, like name@example.com.")
        // Sign-in has no length rule (unchanged); registration keeps 8–128.
        m.email = "amina@example.com"
        m.password = "short"
        XCTAssertTrue(m.validate())
        m.mode = .register
        XCTAssertFalse(m.validate())
        XCTAssertEqual(m.fieldErrors["password"], "Use at least 8 characters.")
        m.password = String(repeating: "a", count: 129)
        XCTAssertFalse(m.validate())
        XCTAssertEqual(m.fieldErrors["password"], "Use at most 128 characters.")
        m.password = String(repeating: "a", count: 128)
        XCTAssertTrue(m.validate())
    }

    func testLivePasswordRequirementAndEditing() {
        let m = AuthViewModel()
        m.mode = .register
        m.password = "1234567"
        XCTAssertFalse(m.passwordHasMinimumLength)
        m.password = "12345678"
        XCTAssertTrue(m.passwordHasMinimumLength)
        m.fieldErrors = ["email": "x", "password": "y"]
        m.errorMessage = "Incorrect email or password."
        m.edited("email")
        XCTAssertNil(m.fieldErrors["email"])
        XCTAssertEqual(m.fieldErrors["password"], "y")
        XCTAssertNil(m.errorMessage, "editing clears the general error")
        m.switchMode()
        XCTAssertEqual(m.mode, .signIn)
        XCTAssertTrue(m.fieldErrors.isEmpty)
    }

    func testInvalidRegistrationSendsNothing() async {
        StubURLProtocol.reset { _ in XCTFail("no request expected"); return (500, "{}") }
        let m = filled(.register, password: "short")
        await m.submit(session: session, hold: .zero)
        XCTAssertEqual(m.phase, .idle)
        XCTAssertEqual(m.fieldErrors["password"], "Use at least 8 characters.")
        XCTAssertTrue(StubURLProtocol.recorded.isEmpty)
        XCTAssertNil(store.load())
    }

    func testFailedLoginNeverSucceedsOrStoresTokens() async {
        StubURLProtocol.reset { _ in
            (401, #"{"error":{"code":"invalid_credentials","message":"Invalid email or password."}}"#)
        }
        let m = filled(.signIn)
        await m.submit(session: session, hold: .zero)
        XCTAssertEqual(m.phase, .idle)
        XCTAssertEqual(m.errorMessage, "Incorrect email or password.")
        XCTAssertEqual(m.password, "correct horse", "kept so the user can correct it")
        XCTAssertNil(store.load())
        XCTAssertNotEqual(session.state, .signedIn)
    }

    func testServerFieldErrorsOnRegistration() async {
        StubURLProtocol.reset { _ in
            (409, #"{"error":{"code":"email_taken","message":"An account with this email already exists.","details":[{"field":"email","message":"is already registered"}]}}"#)
        }
        let m = filled(.register)
        await m.submit(session: session, hold: .zero)
        XCTAssertEqual(m.phase, .idle)
        XCTAssertEqual(m.fieldErrors["email"], "is already registered")
        XCTAssertNotNil(m.errorMessage)
        XCTAssertNil(store.load())
    }

    /// Success: the request is sent once (duplicates ignored), the success
    /// state shows while tokens are not yet stored, then sign-in stores them.
    func testSuccessfulLoginShowsSuccessThenSignsIn() async throws {
        StubURLProtocol.reset { _ in (200, Samples.auth(access: "acc-9", refresh: "ref-9")) }
        let m = filled(.signIn)
        let task = Task { await m.submit(session: session, hold: .milliseconds(300)) }
        await Task.yield()
        XCTAssertEqual(m.phase, .submitting)
        XCTAssertFalse(m.canSubmit)
        await m.submit(session: session, hold: .zero) // a second tap
        for _ in 0..<100 where m.phase != .succeeded { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(m.phase, .succeeded)
        XCTAssertNil(store.load(), "tokens are stored only when signing in")
        XCTAssertNotEqual(session.state, .signedIn)
        XCTAssertEqual(m.password, "", "password cleared once accepted")
        await task.value
        XCTAssertEqual(session.state, .signedIn)
        XCTAssertEqual(store.load()?.accessToken, "acc-9")
        XCTAssertEqual(StubURLProtocol.recorded.count, 1, "duplicate submission ignored")
        XCTAssertEqual(StubURLProtocol.recorded.first?.url?.path, "/api/v1/auth/login")
    }

    func testSuccessfulRegistrationSignsIn() async {
        StubURLProtocol.reset { _ in (201, Samples.auth()) }
        let m = filled(.register)
        m.displayName = " Amina "
        await m.submit(session: session, hold: .zero)
        XCTAssertEqual(m.phase, .succeeded)
        XCTAssertEqual(session.state, .signedIn)
        XCTAssertEqual(session.user?.displayName, "Amina")
        XCTAssertNotNil(store.load())
        XCTAssertEqual(StubURLProtocol.recorded.first?.url?.path, "/api/v1/auth/register")
    }
}
