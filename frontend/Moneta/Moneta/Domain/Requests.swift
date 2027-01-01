import Foundation

// Request bodies. Encoded with snake_case keys; nil optionals are omitted
// unless a type encodes an explicit null on purpose (PATCH clearing a field).

struct RegisterRequest: Encodable, Sendable {
    let email: String
    let password: String
    var displayName: String?
    var deviceName: String?
    var installationId: UUID?
}

struct LoginRequest: Encodable, Sendable {
    let email: String
    let password: String
    var deviceName: String?
    var installationId: UUID?
}

struct RefreshRequest: Encodable, Sendable {
    let refreshToken: String
}

struct UpdateMeRequest: Encodable, Sendable {
    var displayName: String?
    var timezone: String?
    let version: Int64
}

struct VersionRequest: Encodable, Sendable {
    let version: Int64
}

struct CreateAccountRequest: Encodable, Sendable, Equatable {
    let name: String
    let kind: AccountKind
    var institution: String?
    var currency: String? = "KES"
    var openingBalance: Int64?
    var openingDate: LocalDate?
    var sortOrder: Int?
}

/// PATCH body; `institution` is always sent so an empty value clears it (null).
struct UpdateAccountRequest: Encodable, Sendable {
    var name: String?
    var institution: String?
    var sortOrder: Int?
    let version: Int64

    private enum CodingKeys: String, CodingKey { case name, institution, sortOrder, version }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encode(institution, forKey: .institution) // explicit null clears
        try c.encodeIfPresent(sortOrder, forKey: .sortOrder)
        try c.encode(version, forKey: .version)
    }
}

struct CreateCategoryRequest: Encodable, Sendable {
    let name: String
    let kind: CategoryKind
    var icon: String?
    var color: String?
    var sortOrder: Int?
}

/// PATCH body; icon and color are always sent so they can be cleared (null).
struct UpdateCategoryRequest: Encodable, Sendable {
    var name: String?
    var icon: String?
    var color: String?
    var sortOrder: Int?
    let version: Int64

    private enum CodingKeys: String, CodingKey { case name, icon, color, sortOrder, version }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encode(icon, forKey: .icon)
        try c.encode(color, forKey: .color)
        try c.encodeIfPresent(sortOrder, forKey: .sortOrder)
        try c.encode(version, forKey: .version)
    }
}

enum NewTransactionType: String, Encodable, Sendable, CaseIterable, Identifiable {
    case income, expense, transfer
    var id: String { rawValue }
}

struct CreateTransactionRequest: Encodable, Sendable, Equatable {
    let type: NewTransactionType
    let amount: Int64
    var currency: String? = "KES"
    var transactionDate: LocalDate?
    var accountId: UUID?
    var categoryId: UUID?
    var fromAccountId: UUID?
    var toAccountId: UUID?
    var feeAmount: Int64?
    var feeCategoryId: UUID?
    var description: String?
    var payee: String?
    var notes: String?
}

/// Full replacement of a posted transaction (PUT). Type is immutable.
struct CorrectTransactionRequest: Encodable, Sendable, Equatable {
    let amount: Int64
    let transactionDate: LocalDate
    var accountId: UUID?
    var categoryId: UUID?
    var fromAccountId: UUID?
    var toAccountId: UUID?
    var feeAmount: Int64?
    var feeCategoryId: UUID?
    var description: String?
    var payee: String?
    var notes: String?
    let version: Int64
}

struct ReverseTransactionRequest: Encodable, Sendable {
    let version: Int64
    var reason: String?
}

/// Query filters for GET /api/v1/transactions.
struct TransactionFilter: Hashable, Sendable {
    var type: TransactionType?
    var status: String? // posted | reversed | all
    var accountId: UUID?
    var categoryId: UUID?
    var from: LocalDate?
    var to: LocalDate?
    var query: String?

    var isActive: Bool {
        type != nil || accountId != nil || categoryId != nil || from != nil || to != nil
    }

    func queryItems(limit: Int?, cursor: String?) -> [URLQueryItem] {
        var items: [URLQueryItem] = []
        if let type { items.append(.init(name: "type", value: type.rawValue)) }
        if let status { items.append(.init(name: "status", value: status)) }
        if let accountId { items.append(.init(name: "account_id", value: accountId.uuidString.lowercased())) }
        if let categoryId { items.append(.init(name: "category_id", value: categoryId.uuidString.lowercased())) }
        if let from { items.append(.init(name: "from", value: from.description)) }
        if let to { items.append(.init(name: "to", value: to.description)) }
        if let q = query?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty {
            items.append(.init(name: "q", value: String(q.prefix(100))))
        }
        if let limit { items.append(.init(name: "limit", value: String(limit))) }
        if let cursor { items.append(.init(name: "cursor", value: cursor)) }
        return items
    }
}

// MARK: - Investments

struct CreateInvestmentRequest: Encodable, Sendable, Equatable {
    let name: String
    let kind: InvestmentKind
    var institution: String?
    var currency: String? = "KES"
    var initialContribution: Int64?
    var currentValue: Int64?
    var investmentDate: LocalDate?
    /// Everyday account the initial contribution comes from; nil = invested before tracking.
    var fundingAccountId: UUID?
}

/// Contribution (fromAccountId) or withdrawal (toAccountId).
struct InvestmentMoveRequest: Encodable, Sendable, Equatable {
    let amount: Int64
    var fromAccountId: UUID?
    var toAccountId: UUID?
    var transactionDate: LocalDate?
    var description: String?
    var notes: String?
}

struct InvestmentValuationRequest: Encodable, Sendable, Equatable {
    let value: Int64
    var valuationDate: LocalDate?
    var notes: String?
}

// MARK: - Recurring expenses

struct CreateRecurringExpenseRequest: Encodable, Sendable, Equatable {
    let name: String
    let amount: Int64
    var currency: String? = "KES"
    let categoryId: UUID
    var frequency: RecurringFrequency? = .monthly
    let dueDay: Int
    var firstMonth: String?
    var notes: String?
    var remindersEnabled: Bool?
    /// Chooses reminders individually (7 and/or 3 days before); wins over remindersEnabled.
    var reminderDays: [Int]?
    /// Default "Paid from" account (D42). Creating the schedule posts nothing.
    var defaultAccountId: UUID?
}

/// PATCH body; `notes` is always sent so an empty value clears it (null).
struct UpdateRecurringExpenseRequest: Encodable, Sendable {
    var name: String?
    var amount: Int64?
    var categoryId: UUID?
    var dueDay: Int?
    var notes: String?
    var remindersEnabled: Bool?
    var reminderDays: [Int]?
    let version: Int64
    /// Sent only when set (changing the default); absent keeps it.
    var defaultAccountId: UUID? = nil

    private enum CodingKeys: String, CodingKey { case name, amount, categoryId, dueDay, notes, remindersEnabled, reminderDays, version, defaultAccountId }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encodeIfPresent(amount, forKey: .amount)
        try c.encodeIfPresent(categoryId, forKey: .categoryId)
        try c.encodeIfPresent(dueDay, forKey: .dueDay)
        try c.encode(notes, forKey: .notes)
        try c.encodeIfPresent(remindersEnabled, forKey: .remindersEnabled)
        try c.encodeIfPresent(reminderDays, forKey: .reminderDays)
        try c.encodeIfPresent(defaultAccountId, forKey: .defaultAccountId)
        try c.encode(version, forKey: .version)
    }
}

struct PayRecurringPaymentRequest: Encodable, Sendable, Equatable {
    let accountId: UUID
    var amount: Int64?
    var paymentDate: LocalDate?
    var categoryId: UUID?
    var notes: String?
}
