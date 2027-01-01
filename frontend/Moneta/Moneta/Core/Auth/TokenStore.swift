import Foundation
import Security

struct AuthTokens: Codable, Equatable, Sendable {
    var accessToken: String
    var accessTokenExpiresAt: Date
    var refreshToken: String
    var refreshTokenExpiresAt: Date
}

/// Persists the token pair. Implementations must be thread-safe.
protocol TokenStore: Sendable {
    func load() -> AuthTokens?
    func save(_ tokens: AuthTokens)
    func clear()
}

/// Keychain storage, readable only after first unlock and never synced or backed up
/// to other devices (`ThisDeviceOnly`).
final class KeychainTokenStore: TokenStore, @unchecked Sendable {
    private let service: String
    private let account = "auth-tokens"
    private let lock = NSLock()

    init(service: String = "dev.moneta.Moneta.auth") {
        self.service = service
    }

    func load() -> AuthTokens? {
        lock.lock(); defer { lock.unlock() }
        guard let data = Keychain.read(service: service, account: account) else { return nil }
        return try? JSONDecoder().decode(AuthTokens.self, from: data)
    }

    func save(_ tokens: AuthTokens) {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? JSONEncoder().encode(tokens) else { return }
        Keychain.write(data, service: service, account: account)
    }

    func clear() {
        lock.lock(); defer { lock.unlock() }
        Keychain.delete(service: service, account: account)
    }
}

/// In-memory store for tests and previews.
final class InMemoryTokenStore: TokenStore, @unchecked Sendable {
    private var tokens: AuthTokens?
    private let lock = NSLock()

    init(_ tokens: AuthTokens? = nil) { self.tokens = tokens }

    func load() -> AuthTokens? { lock.lock(); defer { lock.unlock() }; return tokens }
    func save(_ tokens: AuthTokens) { lock.lock(); defer { lock.unlock() }; self.tokens = tokens }
    func clear() { lock.lock(); defer { lock.unlock() }; tokens = nil }
}

/// A per-install identifier sent at sign-in so the server can recognise the device (C26).
enum InstallationID {
    static func current(service: String = "dev.moneta.Moneta.install") -> UUID {
        if let data = Keychain.read(service: service, account: "installation-id"),
           let s = String(data: data, encoding: .utf8), let id = UUID(uuidString: s) {
            return id
        }
        let id = UUID()
        Keychain.write(Data(id.uuidString.utf8), service: service, account: "installation-id")
        return id
    }
}

enum Keychain {
    static func read(service: String, account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    static func write(_ data: Data, service: String, account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add.merge(attributes) { $1 }
            SecItemAdd(add as CFDictionary, nil)
        }
    }

    static func delete(service: String, account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
