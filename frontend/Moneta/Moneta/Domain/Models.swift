import Foundation

// Codable models mirroring backend/api/openapi.yaml (v0.3.0). Keys are
// snake_case on the wire (converted by the API client's coders). Monetary
// values are Int64 minor units.

/// A business date (`YYYY-MM-DD`) in the user's time zone. Kept as calendar
/// components, never as an instant, so it can't shift across time zones.
struct LocalDate: Hashable, Comparable, Codable, Sendable, CustomStringConvertible {
    let year: Int
    let month: Int
    let day: Int

    init(year: Int, month: Int, day: Int) {
        self.year = year
        self.month = month
        self.day = day
    }

    init?(string: String) {
        let parts = string.split(separator: "-")
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]),
              (1...12).contains(m), (1...31).contains(d) else { return nil }
        self.init(year: y, month: m, day: d)
    }

    init(date: Date, timeZone: TimeZone = .current) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let c = cal.dateComponents([.year, .month, .day], from: date)
        self.init(year: c.year!, month: c.month!, day: c.day!)
    }

    static func today(in timeZone: TimeZone = .current) -> LocalDate { LocalDate(date: Date(), timeZone: timeZone) }

    var description: String { String(format: "%04d-%02d-%02d", year, month, day) }

    /// Noon on this day in the given time zone (noon avoids DST edge cases in pickers).
    func date(in timeZone: TimeZone = .current) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        return cal.date(from: DateComponents(year: year, month: month, day: day, hour: 12)) ?? Date()
    }

    static func < (a: LocalDate, b: LocalDate) -> Bool {
        (a.year, a.month, a.day) < (b.year, b.month, b.day)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        let s = try c.decode(String.self)
        guard let v = LocalDate(string: s) else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "Invalid date \(s)")
        }
        self = v
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(description)
    }
}

/// `YYYY-MM` month used by the dashboard.
struct YearMonth: Hashable, Comparable, Sendable, CustomStringConvertible {
    let year: Int
    let month: Int

    init(year: Int, month: Int) { self.year = year; self.month = month }
    init(_ date: LocalDate) { self.init(year: date.year, month: date.month) }
    init?(string: String) {
        let p = string.split(separator: "-")
        guard p.count == 2, let y = Int(p[0]), let m = Int(p[1]), (1...12).contains(m) else { return nil }
        self.init(year: y, month: m)
    }

    var description: String { String(format: "%04d-%02d", year, month) }

    func adding(months n: Int) -> YearMonth {
        let total = year * 12 + (month - 1) + n
        return YearMonth(year: total / 12, month: total % 12 + 1)
    }

    var displayName: String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        let date = cal.date(from: DateComponents(year: year, month: month, day: 1)) ?? Date()
        return date.formatted(.dateTime.month(.wide).year())
    }

    static func < (a: YearMonth, b: YearMonth) -> Bool { (a.year, a.month) < (b.year, b.month) }
}

enum RecordStatus: String, Codable, Sendable, CaseIterable {
    case active, archived
}

// MARK: - Auth & profile

struct User: Codable, Hashable, Sendable, Identifiable {
    let id: UUID
    let email: String?
    let displayName: String
    let baseCurrency: String
    let timezone: String
    let createdAt: Date
    let version: Int64

    var timeZone: TimeZone { TimeZone(identifier: timezone) ?? .current }
}

struct AuthResponse: Codable, Sendable {
    let tokenType: String
    let accessToken: String
    let accessTokenExpiresAt: Date
    let refreshToken: String
    let refreshTokenExpiresAt: Date
    let user: User
}

struct SessionInfo: Codable, Hashable, Sendable, Identifiable {
    let id: UUID
    let deviceName: String
    let createdAt: Date
    let lastUsedAt: Date
    let expiresAt: Date
    let current: Bool
}

struct SessionsResponse: Codable, Sendable { let sessions: [SessionInfo] }

// MARK: - Accounts

enum AccountKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case mpesa, bank, cash
    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .mpesa: return "M-Pesa"
        case .bank: return "Bank"
        case .cash: return "Cash"
        }
    }

    var symbol: String {
        switch self {
        case .mpesa: return "iphone.gen3"
        case .bank: return "building.columns"
        case .cash: return "banknote"
        }
    }
}

struct Account: Codable, Hashable, Sendable, Identifiable {
    let id: UUID
    let name: String
    let kind: AccountKind
    let institution: String?
    let currency: String
    let balance: Int64
    let status: RecordStatus
    let archivedAt: Date?
    let sortOrder: Int
    let createdAt: Date
    let updatedAt: Date
    let version: Int64
}

struct AccountsResponse: Codable, Sendable { let accounts: [Account] }

// MARK: - Categories

enum CategoryKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case income, expense
    var id: String { rawValue }
    var displayName: String { self == .income ? "Income" : "Expense" }
}

struct Category: Codable, Hashable, Sendable, Identifiable {
    let id: UUID
    let name: String
    let kind: CategoryKind
    let icon: String?
    let color: String?
    let isDefault: Bool
    let status: RecordStatus
    let sortOrder: Int
    let createdAt: Date
    let updatedAt: Date
    let version: Int64
}

struct CategoriesResponse: Codable, Sendable { let categories: [Category] }

// MARK: - Transactions

enum TransactionType: String, Codable, Sendable, CaseIterable, Identifiable {
    case income, expense, transfer
    case openingBalance = "opening_balance"
    /// A manual change in an investment's value (gain or loss).
    case valuation
    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .income: return "Income"
        case .expense: return "Expense"
        case .transfer: return "Transfer"
        case .openingBalance: return "Opening balance"
        case .valuation: return "Valuation"
        }
    }
}

enum TransactionStatus: String, Codable, Sendable {
    case posted, reversed
}

struct TransactionLine: Codable, Hashable, Sendable {
    let lineNo: Int
    let accountId: UUID?
    let categoryId: UUID?
    let amount: Int64
    let currency: String
}

struct Transaction: Codable, Hashable, Sendable, Identifiable {
    let id: UUID
    let type: TransactionType
    let status: TransactionStatus
    let transactionDate: LocalDate
    let amount: Int64
    let currency: String
    let accountId: UUID?
    let categoryId: UUID?
    let fromAccountId: UUID?
    let toAccountId: UUID?
    let feeAmount: Int64?
    let feeCategoryId: UUID?
    let description: String
    let payee: String?
    let notes: String?
    let lines: [TransactionLine]
    let postedAt: Date?
    let reversedAt: Date?
    let createdAt: Date
    let updatedAt: Date
    let version: Int64

    var isReversed: Bool { status == .reversed }

    /// Signed effect on the user's money for display: income +, expense −,
    /// transfer shows the principal, valuation shows the (already signed) change.
    var signedDisplayAmount: Int64 {
        switch type {
        case .income, .openingBalance, .valuation: return amount
        case .expense: return -amount
        case .transfer: return amount
        }
    }
}

struct JournalLine: Codable, Hashable, Sendable {
    let lineNo: Int
    let ledgerAccountId: UUID
    let ledgerAccountName: String
    let accountId: UUID?
    let categoryId: UUID?
    let amount: Int64
    let currency: String
}

enum JournalEntryKind: String, Codable, Sendable { case standard, reversal }

struct JournalEntry: Codable, Hashable, Sendable, Identifiable {
    let id: UUID
    let entryNo: Int64
    let kind: JournalEntryKind
    let entryDate: LocalDate
    let postedAt: Date
    let reversesEntryId: UUID?
    let lines: [JournalLine]
}

/// `TransactionDetail` = Transaction + journal_entries (allOf in the contract).
struct TransactionDetail: Decodable, Hashable, Sendable {
    let transaction: Transaction
    let journalEntries: [JournalEntry]

    private enum CodingKeys: String, CodingKey { case journalEntries }

    init(from decoder: Decoder) throws {
        transaction = try Transaction(from: decoder)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        journalEntries = try c.decode([JournalEntry].self, forKey: .journalEntries)
    }

    init(transaction: Transaction, journalEntries: [JournalEntry]) {
        self.transaction = transaction
        self.journalEntries = journalEntries
    }
}

struct TransactionsPage: Codable, Sendable {
    let transactions: [Transaction]
    let nextCursor: String?
}

// MARK: - Dashboard

struct DashboardAccount: Codable, Hashable, Sendable, Identifiable {
    let id: UUID
    let name: String
    let kind: AccountKind
    let balance: Int64
}

struct CategorySpending: Codable, Hashable, Sendable, Identifiable {
    let categoryId: UUID
    let name: String
    let icon: String?
    let color: String?
    let amount: Int64
    var id: UUID { categoryId }
}

struct Dashboard: Codable, Hashable, Sendable {
    let month: String
    let currency: String
    /// Everyday accounts only (same as liquidBalance).
    let totalBalance: Int64
    let liquidBalance: Int64
    /// Liquid money only; never includes investments.
    let availableToSpend: Int64
    let investmentValue: Int64
    let totalAssets: Int64
    let totalLiabilities: Int64
    let netWorth: Int64
    let monthlyIncome: Int64
    let monthlyExpenses: Int64
    let netCashFlow: Int64
    let accounts: [DashboardAccount]
    let recentTransactions: [Transaction]
    let spendingByCategory: [CategorySpending]
}

// MARK: - Investments

enum InvestmentKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case mmf
    case treasuryBill = "treasury_bill"
    case treasuryBond = "treasury_bond"
    case stock, etf
    case otherInvestment = "other_investment"
    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .mmf: return "Money market fund"
        case .treasuryBill: return "Treasury bill"
        case .treasuryBond: return "Treasury bond"
        case .stock: return "Stocks"
        case .etf: return "ETF"
        case .otherInvestment: return "Other investment"
        }
    }

    var shortName: String {
        switch self {
        case .mmf: return "MMF"
        case .treasuryBill: return "T-Bill"
        case .treasuryBond: return "T-Bond"
        case .stock: return "Stocks"
        case .etf: return "ETF"
        case .otherInvestment: return "Other"
        }
    }

    var tagline: String {
        switch self {
        case .mmf: return "Earns interest daily"
        case .treasuryBill: return "Short-term government"
        case .treasuryBond: return "Long-term government"
        case .stock: return "Shares in companies"
        case .etf: return "A basket of assets"
        case .otherInvestment: return "Anything else"
        }
    }

    var symbol: String {
        switch self {
        case .mmf: return "drop.circle.fill"
        case .treasuryBill: return "doc.text.fill"
        case .treasuryBond: return "building.columns.fill"
        case .stock: return "chart.bar.xaxis"
        case .etf: return "square.stack.3d.up.fill"
        case .otherInvestment: return "sparkles"
        }
    }
}

struct LastValuation: Codable, Hashable, Sendable {
    let date: LocalDate
    let value: Int64
}

/// An investment tracked manually. currentValue = netContributions + gainLoss.
struct Investment: Codable, Hashable, Sendable, Identifiable {
    let id: UUID
    let name: String
    let kind: InvestmentKind
    let institution: String?
    let currency: String
    let currentValue: Int64
    let contributions: Int64
    let withdrawals: Int64
    let netContributions: Int64
    let gainLoss: Int64
    let lastValuation: LastValuation?
    let status: RecordStatus
    let archivedAt: Date?
    let sortOrder: Int
    let createdAt: Date
    let updatedAt: Date
    let version: Int64
}

struct InvestmentOverview: Codable, Hashable, Sendable {
    let currency: String
    let totalValue: Int64
    let totalContributions: Int64
    let totalWithdrawals: Int64
    let totalNetContributions: Int64
    let totalGainLoss: Int64
    let investments: [Investment]
}

enum ValuationStatus: String, Codable, Sendable { case active, reversed }

struct InvestmentValuation: Codable, Hashable, Sendable, Identifiable {
    let id: UUID
    let investmentId: UUID
    let valuationDate: LocalDate
    let value: Int64
    let previousValue: Int64
    let change: Int64
    let transactionId: UUID?
    let status: ValuationStatus
    let notes: String?
    let createdAt: Date
}

struct ValuationsResponse: Codable, Sendable { let valuations: [InvestmentValuation] }

// MARK: - Recurring expenses

enum RecurringFrequency: String, Codable, Sendable { case monthly }
enum RecurringStatus: String, Codable, Sendable { case active, paused, removed }

/// Shown to the user. `overdue` is derived by the server from the due date.
enum RecurringPaymentStatus: String, Codable, Sendable, CaseIterable {
    case pending, overdue, paid, skipped, cancelled

    var label: String {
        switch self {
        case .pending: return "Pending"
        case .overdue: return "Overdue"
        case .paid: return "Paid"
        case .skipped: return "Paused"
        case .cancelled: return "Cancelled"
        }
    }

    var isUnpaid: Bool { self == .pending || self == .overdue }
}

struct RecurringNextPayment: Codable, Hashable, Sendable {
    let id: UUID
    let dueDate: LocalDate
    let expectedAmount: Int64
    let status: RecurringPaymentStatus
}

struct RecurringExpense: Codable, Hashable, Sendable, Identifiable {
    let id: UUID
    let name: String
    let amount: Int64
    let currency: String
    let categoryId: UUID
    let frequency: RecurringFrequency
    let dueDay: Int
    let startMonth: String
    let status: RecurringStatus
    let pausedAt: Date?
    let removedAt: Date?
    let notes: String?
    let remindersEnabled: Bool
    /// Reminders chosen, in days before the due date (any of 7 and 3).
    let reminderDays: [Int]
    /// Default "Paid from" account (D42): preselected when paying; never posts.
    var defaultAccountId: UUID? = nil
    let nextPayment: RecurringNextPayment?
    let createdAt: Date
    let updatedAt: Date
    let version: Int64
}

struct RecurringPayment: Codable, Hashable, Sendable, Identifiable {
    let id: UUID
    let recurringExpenseId: UUID
    let name: String
    let month: String
    let dueDate: LocalDate
    let expectedAmount: Int64
    let currency: String
    let categoryId: UUID
    let status: RecurringPaymentStatus
    let paidAmount: Int64?
    let paymentDate: LocalDate?
    let accountId: UUID?
    let transactionId: UUID?
    /// The expense's reminder choice (days before the due date).
    var reminderDays: [Int]? = nil
    /// The expense's default "Paid from" account (D42), for preselection.
    var defaultAccountId: UUID? = nil
    let version: Int64
}

/// `RecurringExpenseDetail` = RecurringExpense + payments (allOf in the contract).
struct RecurringExpenseDetail: Decodable, Hashable, Sendable {
    let expense: RecurringExpense
    let payments: [RecurringPayment]

    private enum CodingKeys: String, CodingKey { case payments }

    init(from decoder: Decoder) throws {
        expense = try RecurringExpense(from: decoder)
        payments = try decoder.container(keyedBy: CodingKeys.self).decode([RecurringPayment].self, forKey: .payments)
    }
}

struct RecurringTotals: Codable, Hashable, Sendable {
    let expected: Int64
    let paid: Int64
    let pending: Int64
    let overdue: Int64
}

struct RecurringMonth: Codable, Hashable, Sendable {
    let month: String
    let currency: String
    let today: LocalDate
    let totals: RecurringTotals
    let payments: [RecurringPayment]
}

struct RecurringExpensesResponse: Codable, Sendable { let recurringExpenses: [RecurringExpense] }

/// Unpaid payments the device schedules reminders for.
struct RecurringUpcoming: Codable, Hashable, Sendable {
    let today: LocalDate
    let through: LocalDate
    let payments: [RecurringPayment]
}
