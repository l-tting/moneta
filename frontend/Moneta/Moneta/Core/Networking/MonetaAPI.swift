import Foundation

/// Typed operations of the Moneta API (backend/api/openapi.yaml). Every
/// endpoint the app uses goes through here, so the contract mapping lives in one place.
struct MonetaAPI: Sendable {
    let client: APIClient

    private func id(_ uuid: UUID) -> String { uuid.uuidString.lowercased() }

    private func body<T: Encodable>(_ value: T) throws -> Data { try client.encode(value) }

    // MARK: Auth

    func register(_ request: RegisterRequest) async throws -> AuthResponse {
        try await client.send(Endpoint(method: "POST", path: "/api/v1/auth/register",
                                       body: body(request), requiresAuth: false))
    }

    func login(_ request: LoginRequest) async throws -> AuthResponse {
        try await client.send(Endpoint(method: "POST", path: "/api/v1/auth/login",
                                       body: body(request), requiresAuth: false))
    }

    func logout() async throws {
        try await client.sendNoContent(Endpoint(method: "POST", path: "/api/v1/auth/logout"))
    }

    func sessions() async throws -> [SessionInfo] {
        try await client.send(Endpoint(method: "GET", path: "/api/v1/auth/sessions"), as: SessionsResponse.self).sessions
    }

    func revokeSession(_ sessionID: UUID) async throws {
        try await client.sendNoContent(Endpoint(method: "DELETE", path: "/api/v1/auth/sessions/\(id(sessionID))"))
    }

    // MARK: Profile

    func me() async throws -> User {
        try await client.send(Endpoint(method: "GET", path: "/api/v1/me"))
    }

    func updateMe(_ request: UpdateMeRequest) async throws -> User {
        try await client.send(Endpoint(method: "PATCH", path: "/api/v1/me", body: body(request)))
    }

    // MARK: Accounts

    func accounts(status: String = "active") async throws -> [Account] {
        try await client.send(Endpoint(method: "GET", path: "/api/v1/accounts",
                                       query: [URLQueryItem(name: "status", value: status)]),
                              as: AccountsResponse.self).accounts
    }

    func account(_ accountID: UUID) async throws -> Account {
        try await client.send(Endpoint(method: "GET", path: "/api/v1/accounts/\(id(accountID))"))
    }

    func createAccount(_ request: CreateAccountRequest, idempotencyKey: String) async throws -> Account {
        try await client.send(Endpoint(method: "POST", path: "/api/v1/accounts", body: body(request),
                                       idempotencyKey: idempotencyKey))
    }

    func updateAccount(_ accountID: UUID, _ request: UpdateAccountRequest) async throws -> Account {
        try await client.send(Endpoint(method: "PATCH", path: "/api/v1/accounts/\(id(accountID))", body: body(request)))
    }

    func archiveAccount(_ accountID: UUID, version: Int64) async throws -> Account {
        try await client.send(Endpoint(method: "POST", path: "/api/v1/accounts/\(id(accountID))/archive",
                                       body: body(VersionRequest(version: version))))
    }

    func unarchiveAccount(_ accountID: UUID, version: Int64) async throws -> Account {
        try await client.send(Endpoint(method: "POST", path: "/api/v1/accounts/\(id(accountID))/unarchive",
                                       body: body(VersionRequest(version: version))))
    }

    // MARK: Categories

    func categories(kind: CategoryKind? = nil, status: String = "active") async throws -> [Category] {
        var query = [URLQueryItem(name: "status", value: status)]
        if let kind { query.append(URLQueryItem(name: "kind", value: kind.rawValue)) }
        return try await client.send(Endpoint(method: "GET", path: "/api/v1/categories", query: query),
                                     as: CategoriesResponse.self).categories
    }

    func createCategory(_ request: CreateCategoryRequest) async throws -> Category {
        try await client.send(Endpoint(method: "POST", path: "/api/v1/categories", body: body(request)))
    }

    func updateCategory(_ categoryID: UUID, _ request: UpdateCategoryRequest) async throws -> Category {
        try await client.send(Endpoint(method: "PATCH", path: "/api/v1/categories/\(id(categoryID))", body: body(request)))
    }

    func archiveCategory(_ categoryID: UUID, version: Int64) async throws -> Category {
        try await client.send(Endpoint(method: "POST", path: "/api/v1/categories/\(id(categoryID))/archive",
                                       body: body(VersionRequest(version: version))))
    }

    func unarchiveCategory(_ categoryID: UUID, version: Int64) async throws -> Category {
        try await client.send(Endpoint(method: "POST", path: "/api/v1/categories/\(id(categoryID))/unarchive",
                                       body: body(VersionRequest(version: version))))
    }

    // MARK: Transactions

    func transactions(filter: TransactionFilter, limit: Int = 50, cursor: String? = nil) async throws -> TransactionsPage {
        try await client.send(Endpoint(method: "GET", path: "/api/v1/transactions",
                                       query: filter.queryItems(limit: limit, cursor: cursor)))
    }

    func transaction(_ transactionID: UUID) async throws -> TransactionDetail {
        try await client.send(Endpoint(method: "GET", path: "/api/v1/transactions/\(id(transactionID))"))
    }

    func createTransaction(_ request: CreateTransactionRequest, idempotencyKey: String) async throws -> Transaction {
        try await client.send(Endpoint(method: "POST", path: "/api/v1/transactions", body: body(request),
                                       idempotencyKey: idempotencyKey))
    }

    func correctTransaction(_ transactionID: UUID, _ request: CorrectTransactionRequest,
                            idempotencyKey: String) async throws -> Transaction {
        try await client.send(Endpoint(method: "PUT", path: "/api/v1/transactions/\(id(transactionID))",
                                       body: body(request), idempotencyKey: idempotencyKey))
    }

    func reverseTransaction(_ transactionID: UUID, _ request: ReverseTransactionRequest,
                            idempotencyKey: String) async throws -> Transaction {
        try await client.send(Endpoint(method: "POST", path: "/api/v1/transactions/\(id(transactionID))/reverse",
                                       body: body(request), idempotencyKey: idempotencyKey))
    }

    // MARK: Investments

    func investments(status: String = "active") async throws -> InvestmentOverview {
        try await client.send(Endpoint(method: "GET", path: "/api/v1/investments",
                                       query: [URLQueryItem(name: "status", value: status)]))
    }

    func investment(_ investmentID: UUID) async throws -> Investment {
        try await client.send(Endpoint(method: "GET", path: "/api/v1/investments/\(id(investmentID))"))
    }

    func createInvestment(_ request: CreateInvestmentRequest, idempotencyKey: String) async throws -> Investment {
        try await client.send(Endpoint(method: "POST", path: "/api/v1/investments", body: body(request),
                                       idempotencyKey: idempotencyKey))
    }

    func updateInvestment(_ investmentID: UUID, _ request: UpdateAccountRequest) async throws -> Investment {
        try await client.send(Endpoint(method: "PATCH", path: "/api/v1/investments/\(id(investmentID))", body: body(request)))
    }

    func archiveInvestment(_ investmentID: UUID, version: Int64) async throws -> Investment {
        try await client.send(Endpoint(method: "POST", path: "/api/v1/investments/\(id(investmentID))/archive",
                                       body: body(VersionRequest(version: version))))
    }

    func unarchiveInvestment(_ investmentID: UUID, version: Int64) async throws -> Investment {
        try await client.send(Endpoint(method: "POST", path: "/api/v1/investments/\(id(investmentID))/unarchive",
                                       body: body(VersionRequest(version: version))))
    }

    func contribute(to investmentID: UUID, _ request: InvestmentMoveRequest, idempotencyKey: String) async throws -> Transaction {
        try await client.send(Endpoint(method: "POST", path: "/api/v1/investments/\(id(investmentID))/contributions",
                                       body: body(request), idempotencyKey: idempotencyKey))
    }

    func withdraw(from investmentID: UUID, _ request: InvestmentMoveRequest, idempotencyKey: String) async throws -> Transaction {
        try await client.send(Endpoint(method: "POST", path: "/api/v1/investments/\(id(investmentID))/withdrawals",
                                       body: body(request), idempotencyKey: idempotencyKey))
    }

    func valuations(_ investmentID: UUID) async throws -> [InvestmentValuation] {
        try await client.send(Endpoint(method: "GET", path: "/api/v1/investments/\(id(investmentID))/valuations"),
                              as: ValuationsResponse.self).valuations
    }

    func recordValuation(_ investmentID: UUID, _ request: InvestmentValuationRequest,
                         idempotencyKey: String) async throws -> InvestmentValuation {
        try await client.send(Endpoint(method: "POST", path: "/api/v1/investments/\(id(investmentID))/valuations",
                                       body: body(request), idempotencyKey: idempotencyKey))
    }

    // MARK: Recurring expenses

    func recurringExpenses(status: String = "all") async throws -> [RecurringExpense] {
        try await client.send(Endpoint(method: "GET", path: "/api/v1/recurring-expenses",
                                       query: [URLQueryItem(name: "status", value: status)]),
                              as: RecurringExpensesResponse.self).recurringExpenses
    }

    func recurringExpense(_ expenseID: UUID) async throws -> RecurringExpenseDetail {
        try await client.send(Endpoint(method: "GET", path: "/api/v1/recurring-expenses/\(id(expenseID))"))
    }

    func createRecurringExpense(_ request: CreateRecurringExpenseRequest, idempotencyKey: String) async throws -> RecurringExpenseDetail {
        try await client.send(Endpoint(method: "POST", path: "/api/v1/recurring-expenses", body: body(request),
                                       idempotencyKey: idempotencyKey))
    }

    func updateRecurringExpense(_ expenseID: UUID, _ request: UpdateRecurringExpenseRequest) async throws -> RecurringExpenseDetail {
        try await client.send(Endpoint(method: "PATCH", path: "/api/v1/recurring-expenses/\(id(expenseID))", body: body(request)))
    }

    func pauseRecurringExpense(_ expenseID: UUID, version: Int64) async throws -> RecurringExpenseDetail {
        try await client.send(Endpoint(method: "POST", path: "/api/v1/recurring-expenses/\(id(expenseID))/pause",
                                       body: body(VersionRequest(version: version))))
    }

    func resumeRecurringExpense(_ expenseID: UUID, version: Int64) async throws -> RecurringExpenseDetail {
        try await client.send(Endpoint(method: "POST", path: "/api/v1/recurring-expenses/\(id(expenseID))/resume",
                                       body: body(VersionRequest(version: version))))
    }

    func removeRecurringExpense(_ expenseID: UUID, version: Int64) async throws -> RecurringExpenseDetail {
        try await client.send(Endpoint(method: "POST", path: "/api/v1/recurring-expenses/\(id(expenseID))/remove",
                                       body: body(VersionRequest(version: version))))
    }

    func upcomingRecurringPayments(days: Int = 45) async throws -> RecurringUpcoming {
        try await client.send(Endpoint(method: "GET", path: "/api/v1/recurring-payments/upcoming",
                                       query: [URLQueryItem(name: "days", value: String(days))]))
    }

    func recurringMonth(_ month: YearMonth?) async throws -> RecurringMonth {
        var query: [URLQueryItem] = []
        if let month { query.append(URLQueryItem(name: "month", value: month.description)) }
        return try await client.send(Endpoint(method: "GET", path: "/api/v1/recurring-payments", query: query))
    }

    func payRecurringPayment(_ paymentID: UUID, _ request: PayRecurringPaymentRequest,
                             idempotencyKey: String) async throws -> RecurringPayment {
        try await client.send(Endpoint(method: "POST", path: "/api/v1/recurring-payments/\(id(paymentID))/pay",
                                       body: body(request), idempotencyKey: idempotencyKey))
    }

    // MARK: Dashboard

    func dashboard(month: YearMonth?) async throws -> Dashboard {
        var query: [URLQueryItem] = []
        if let month { query.append(URLQueryItem(name: "month", value: month.description)) }
        return try await client.send(Endpoint(method: "GET", path: "/api/v1/dashboard", query: query))
    }
}
