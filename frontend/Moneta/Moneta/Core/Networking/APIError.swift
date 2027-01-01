import Foundation

/// The backend's error envelope: {"error": {"code", "message", "request_id", "details"}}.
struct ErrorEnvelope: Decodable, Sendable {
    struct Body: Decodable, Sendable {
        let code: String
        let message: String
        let requestId: String?
        let details: [FieldError]?
    }
    let error: Body
}

struct FieldError: Decodable, Hashable, Sendable {
    let field: String
    let message: String
}

enum APIError: Error, Equatable, LocalizedError {
    /// A response with the error envelope. Branch on `code`.
    case server(status: Int, code: String, message: String, requestId: String?, details: [FieldError])
    /// The session can't be recovered; the user must sign in again.
    case unauthenticated
    /// Network failure (offline, server unreachable, timeout).
    case transport(String)
    /// The response didn't match the contract.
    case decoding(String)
    /// Non-JSON error response.
    case http(status: Int)

    var code: String? {
        if case let .server(_, code, _, _, _) = self { return code }
        if case .unauthenticated = self { return "unauthorized" }
        return nil
    }

    var status: Int? {
        switch self {
        case let .server(status, _, _, _, _), let .http(status): return status
        default: return nil
        }
    }

    var errorDescription: String? {
        switch self {
        case let .server(_, code, message, _, details):
            if let friendly = Self.friendlyMessages[code] { return friendly }
            if !details.isEmpty {
                return details.map { "\(Self.fieldName($0.field)): \($0.message)" }.joined(separator: "\n")
            }
            return message
        case .unauthenticated: return "Your session has ended. Please sign in again."
        case .transport: return "Can't reach the Moneta server. Check your connection and server address."
        case .decoding: return "The server sent an unexpected response."
        case let .http(status): return "The server returned an error (\(status))."
        }
    }

    /// Request ID to quote in bug reports.
    var requestId: String? {
        if case let .server(_, _, _, requestId, _) = self { return requestId }
        return nil
    }

    private static func fieldName(_ field: String) -> String {
        field.replacingOccurrences(of: "_", with: " ").capitalized
    }

    static let friendlyMessages: [String: String] = [
        "invalid_credentials": "Incorrect email or password.",
        "email_taken": "An account with this email already exists.",
        "rate_limited": "Too many attempts. Please wait a moment and try again.",
        "account_not_empty": "This account still has money in it. Transfer the balance out before archiving it.",
        "version_conflict": "This item was changed elsewhere. Refresh and try again.",
        "already_reversed": "This transaction has already been reversed.",
        "transaction_reversed": "This transaction has been reversed and can't be changed.",
        "future_date": "The date can't be in the future.",
        "inactive_account": "That account is archived. Choose an active account.",
        "inactive_category": "That category is archived. Choose an active category.",
        "same_account": "Choose two different accounts.",
        "name_taken": "That name is already in use.",
        "category_kind_mismatch": "That category doesn't match the transaction type.",
        "not_found": "This item no longer exists.",
    ]
}
