import XCTest
@testable import Moneta

/// JSON samples written to match backend/api/openapi.yaml.
enum Samples {
    static let user = """
    {"id":"0193f0a4-1111-7000-8000-000000000001","email":"amina@example.com","display_name":"Amina",
     "base_currency":"KES","timezone":"Africa/Nairobi","created_at":"2026-12-25T10:00:00.123456789Z","version":1}
    """

    static func auth(access: String = "access-1", refresh: String = "refresh-1") -> String {
        """
        {"token_type":"Bearer","access_token":"\(access)","access_token_expires_at":"2026-12-25T10:15:00Z",
         "refresh_token":"\(refresh)","refresh_token_expires_at":"2027-01-24T10:00:00Z","user":\(user)}
        """
    }

    static let expense = """
    {"id":"0193f0a4-2222-7000-8000-000000000002","type":"expense","status":"posted","transaction_date":"2026-12-24",
     "amount":150000,"currency":"KES","account_id":"0193f0a4-3333-7000-8000-000000000003",
     "category_id":"0193f0a4-4444-7000-8000-000000000004","from_account_id":null,"to_account_id":null,
     "fee_amount":null,"fee_category_id":null,"description":"Lunch","payee":null,"notes":null,
     "lines":[{"line_no":1,"account_id":"0193f0a4-3333-7000-8000-000000000003","category_id":null,"amount":-150000,"currency":"KES"},
              {"line_no":2,"account_id":null,"category_id":"0193f0a4-4444-7000-8000-000000000004","amount":150000,"currency":"KES"}],
     "posted_at":"2026-12-24T12:00:00Z","reversed_at":null,
     "created_at":"2026-12-24T12:00:00Z","updated_at":"2026-12-24T12:00:00Z","version":1}
    """

    static let transferMinimal = """
    {"id":"0193f0a4-5555-7000-8000-000000000005","type":"transfer","status":"reversed","transaction_date":"2026-12-20",
     "amount":500000,"currency":"KES","from_account_id":"0193f0a4-3333-7000-8000-000000000003",
     "to_account_id":"0193f0a4-6666-7000-8000-000000000006","fee_amount":3000,"description":"",
     "lines":[],"created_at":"2026-12-20T09:00:00+03:00","updated_at":"2026-12-21T09:00:00Z","version":2}
    """
}

final class DecodingTests: XCTestCase {
    private let decoder = JSONCoding.makeDecoder()

    func testDecodesTransactionWithNullFields() throws {
        let t = try decoder.decode(Transaction.self, from: Data(Samples.expense.utf8))
        XCTAssertEqual(t.type, .expense)
        XCTAssertEqual(t.amount, 150_000)
        XCTAssertEqual(t.transactionDate, LocalDate(year: 2026, month: 12, day: 24))
        XCTAssertNil(t.payee)
        XCTAssertNil(t.feeAmount)
        XCTAssertEqual(t.lines.count, 2)
        XCTAssertEqual(t.lines.reduce(0) { $0 + $1.amount }, 0)
        XCTAssertEqual(t.signedDisplayAmount, -150_000)
    }

    func testDecodesTransactionWithOmittedOptionalFields() throws {
        let t = try decoder.decode(Transaction.self, from: Data(Samples.transferMinimal.utf8))
        XCTAssertEqual(t.type, .transfer)
        XCTAssertTrue(t.isReversed)
        XCTAssertEqual(t.feeAmount, 3_000)
        XCTAssertNil(t.accountId)
        XCTAssertNil(t.postedAt)
    }

    func testDecodesTransactionDetail() throws {
        let json = String(Samples.expense.trimmingCharacters(in: .whitespacesAndNewlines).dropLast()) + """
        ,"journal_entries":[{"id":"0193f0a4-7777-7000-8000-000000000007","entry_no":12,"kind":"standard",
          "entry_date":"2026-12-24","posted_at":"2026-12-24T12:00:00Z","reverses_entry_id":null,
          "lines":[{"line_no":1,"ledger_account_id":"0193f0a4-8888-7000-8000-000000000008","ledger_account_name":"M-Pesa",
                    "account_id":"0193f0a4-3333-7000-8000-000000000003","category_id":null,"amount":-150000,"currency":"KES"},
                   {"line_no":2,"ledger_account_id":"0193f0a4-9999-7000-8000-000000000009","ledger_account_name":"Food",
                    "account_id":null,"category_id":"0193f0a4-4444-7000-8000-000000000004","amount":150000,"currency":"KES"}]}]}
        """
        let detail = try decoder.decode(TransactionDetail.self, from: Data(json.utf8))
        XCTAssertEqual(detail.transaction.description, "Lunch")
        XCTAssertEqual(detail.journalEntries.first?.entryNo, 12)
        XCTAssertEqual(detail.journalEntries.first?.kind, .standard)
        XCTAssertEqual(detail.journalEntries.first?.lines.map(\.amount).reduce(0, +), 0)
    }

    func testDecodesDashboard() throws {
        let json = """
        {"month":"2026-12","currency":"KES","total_balance":1250000,"liquid_balance":1250000,"available_to_spend":1250000,
         "investment_value":3000000,"total_assets":4250000,"total_liabilities":0,"net_worth":4250000,
         "monthly_income":5000000,"monthly_expenses":150000,
         "net_cash_flow":4850000,
         "accounts":[{"id":"0193f0a4-3333-7000-8000-000000000003","name":"M-Pesa","kind":"mpesa","balance":1250000}],
         "recent_transactions":[\(Samples.expense)],
         "spending_by_category":[{"category_id":"0193f0a4-4444-7000-8000-000000000004","name":"Food","icon":null,"color":"#C2413A","amount":150000}]}
        """
        let d = try decoder.decode(Dashboard.self, from: Data(json.utf8))
        XCTAssertEqual(d.totalBalance, 1_250_000)
        XCTAssertEqual(d.availableToSpend, d.liquidBalance)
        XCTAssertEqual(d.totalAssets, d.liquidBalance + d.investmentValue)
        XCTAssertEqual(d.netWorth, d.totalAssets - d.totalLiabilities)
        XCTAssertEqual(d.netCashFlow, d.monthlyIncome - d.monthlyExpenses)
        XCTAssertEqual(d.accounts.first?.kind, .mpesa)
        XCTAssertEqual(d.recentTransactions.count, 1)
        XCTAssertEqual(d.spendingByCategory.first?.color, "#C2413A")
    }

    func testDecodesAccountCategoryAndAuth() throws {
        let account = """
        {"id":"0193f0a4-3333-7000-8000-000000000003","name":"Equity","kind":"bank","institution":null,"currency":"KES",
         "balance":-500,"status":"archived","archived_at":"2026-12-25T10:00:00Z","sort_order":0,
         "created_at":"2026-12-01T10:00:00Z","updated_at":"2026-12-25T10:00:00Z","version":3}
        """
        let a = try decoder.decode(Account.self, from: Data(account.utf8))
        XCTAssertEqual(a.kind, .bank)
        XCTAssertEqual(a.status, .archived)
        XCTAssertEqual(a.balance, -500)

        let category = """
        {"id":"0193f0a4-4444-7000-8000-000000000004","name":"Food","kind":"expense","icon":"fork.knife","color":null,
         "is_default":true,"status":"active","sort_order":1,"created_at":"2026-12-01T10:00:00Z",
         "updated_at":"2026-12-01T10:00:00Z","version":1}
        """
        let c = try decoder.decode(Category.self, from: Data(category.utf8))
        XCTAssertTrue(c.isDefault)
        XCTAssertNil(c.color)

        let auth = try decoder.decode(AuthResponse.self, from: Data(Samples.auth().utf8))
        XCTAssertEqual(auth.user.displayName, "Amina")
        XCTAssertEqual(auth.refreshToken, "refresh-1")
    }

    func testDecodesErrorEnvelope() throws {
        let json = """
        {"error":{"code":"validation_failed","message":"The request is invalid.","request_id":"abc",
         "details":[{"field":"amount","message":"must be positive"}]}}
        """
        let e = try decoder.decode(ErrorEnvelope.self, from: Data(json.utf8))
        XCTAssertEqual(e.error.code, "validation_failed")
        XCTAssertEqual(e.error.details?.first?.field, "amount")
    }

    func testEncodesRequestsInSnakeCase() throws {
        var r = CreateTransactionRequest(type: .transfer, amount: 10_000)
        r.fromAccountId = UUID(uuidString: "0193F0A4-3333-7000-8000-000000000003")
        r.transactionDate = LocalDate(year: 2026, month: 12, day: 25)
        let json = String(decoding: try JSONCoding.makeEncoder().encode(r), as: UTF8.self)
        XCTAssertTrue(json.contains("\"from_account_id\""))
        XCTAssertTrue(json.contains("\"transaction_date\":\"2026-12-25\""))
        XCTAssertTrue(json.contains("\"type\":\"transfer\""))
        XCTAssertFalse(json.contains("to_account_id"), "nil optionals are omitted")

        let patch = UpdateAccountRequest(name: "Cash", institution: nil, version: 2)
        let patchJSON = String(decoding: try JSONCoding.makeEncoder().encode(patch), as: UTF8.self)
        XCTAssertTrue(patchJSON.contains("\"institution\":null"), "PATCH sends explicit null to clear")
    }
}
