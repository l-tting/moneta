import XCTest
@testable import Moneta

@MainActor
final class InvestmentTests: XCTestCase {
    private let decoder = JSONCoding.makeDecoder()

    static let investmentJSON = """
    {"id":"0193f0a4-5555-7000-8000-000000000005","name":"CIC MMF","kind":"mmf","institution":"CIC","currency":"KES",
     "current_value":2135000,"contributions":2100000,"withdrawals":0,"net_contributions":2100000,"gain_loss":35000,
     "last_valuation":{"date":"2026-12-20","value":2135000},"status":"active","archived_at":null,"sort_order":0,
     "created_at":"2026-12-01T10:00:00Z","updated_at":"2026-12-20T10:00:00Z","version":1}
    """

    private func investment(value: Int64 = 2_135_000) throws -> Investment {
        try decoder.decode(Investment.self, from: Data(Self.investmentJSON
            .replacingOccurrences(of: "\"current_value\":2135000", with: "\"current_value\":\(value)").utf8))
    }

    func testKindValuesMatchContract() {
        XCTAssertEqual(InvestmentKind.allCases.map(\.rawValue),
                       ["mmf", "treasury_bill", "treasury_bond", "stock", "etf", "other_investment"])
    }

    func testDecodesInvestmentOverviewAndValuation() throws {
        let inv = try investment()
        XCTAssertEqual(inv.kind, .mmf)
        XCTAssertEqual(inv.currentValue, inv.netContributions + inv.gainLoss)
        XCTAssertEqual(inv.lastValuation?.date, LocalDate(year: 2026, month: 12, day: 20))

        let overview = """
        {"currency":"KES","total_value":2135000,"total_contributions":2100000,"total_withdrawals":0,
         "total_net_contributions":2100000,"total_gain_loss":35000,"investments":[\(Self.investmentJSON)]}
        """
        let o = try decoder.decode(InvestmentOverview.self, from: Data(overview.utf8))
        XCTAssertEqual(o.investments.count, 1)
        XCTAssertEqual(o.totalValue, o.totalNetContributions + o.totalGainLoss)

        let valuation = """
        {"id":"0193f0a4-6666-7000-8000-000000000006","investment_id":"0193f0a4-5555-7000-8000-000000000005",
         "valuation_date":"2026-12-20","value":2135000,"previous_value":2100000,"change":35000,
         "transaction_id":null,"status":"reversed","notes":null,"created_at":"2026-12-20T10:00:00Z"}
        """
        let v = try decoder.decode(InvestmentValuation.self, from: Data(valuation.utf8))
        XCTAssertEqual(v.status, .reversed)
        XCTAssertEqual(v.change, v.value - v.previousValue)
    }

    func testValuationTransactionDecodesWithSignedAmount() throws {
        let json = Samples.expense
            .replacingOccurrences(of: "\"type\":\"expense\"", with: "\"type\":\"valuation\"")
            .replacingOccurrences(of: "\"amount\":150000", with: "\"amount\":-60000")
        let t = try decoder.decode(Transaction.self, from: Data(json.utf8))
        XCTAssertEqual(t.type, .valuation)
        XCTAssertEqual(t.signedDisplayAmount, -60_000, "a loss shows as negative")
    }

    func testEncodesRequestsInSnakeCase() throws {
        var r = CreateInvestmentRequest(name: "T-Bill", kind: .treasuryBill)
        r.initialContribution = 5_000_000
        r.fundingAccountId = UUID(uuidString: "0193f0a4-3333-7000-8000-000000000003")
        let json = String(decoding: try JSONCoding.makeEncoder().encode(r), as: UTF8.self)
        XCTAssertTrue(json.contains("\"kind\":\"treasury_bill\""), json)
        XCTAssertTrue(json.contains("\"initial_contribution\":5000000"), json)
        XCTAssertTrue(json.contains("\"funding_account_id\""), json)
        XCTAssertFalse(json.contains("current_value"), "nil optionals are omitted: \(json)")
    }

    func testPercentUsesIntegerMath() {
        XCTAssertEqual(InvestmentMath.percent(gain: 35_000, base: 2_100_000), "+1.66%")
        XCTAssertEqual(InvestmentMath.percent(gain: -600_000, base: 3_000_000), "-20.00%")
        XCTAssertEqual(InvestmentMath.percent(gain: 0, base: 100), "0.00%")
        XCTAssertNil(InvestmentMath.percent(gain: 10, base: 0))
        XCTAssertNil(InvestmentMath.percent(gain: .max, base: 1), "overflow is not shown")
    }

    func testAddInvestmentValidation() throws {
        let model = AddInvestmentViewModel()
        XCTAssertNil(model.makeRequest())
        XCTAssertNotNil(model.fieldErrors[.kind])
        XCTAssertNotNil(model.fieldErrors[.name])

        model.kind = .stock
        model.name = "  Safaricom "
        model.currentValueText = "100"
        XCTAssertNil(model.makeRequest(), "a value without an amount invested")
        XCTAssertNotNil(model.fieldErrors[.contribution])

        model.contributionText = "30,000"
        model.currentValueText = "24,000.50"
        let r = try XCTUnwrap(model.makeRequest())
        XCTAssertEqual(r.name, "Safaricom")
        XCTAssertEqual(r.kind, .stock)
        XCTAssertEqual(r.initialContribution, 3_000_000)
        XCTAssertEqual(r.currentValue, 2_400_050)
        XCTAssertNil(r.fundingAccountId, "already invested: no account moves")

        model.source = .fromAccount
        XCTAssertNil(model.makeRequest())
        XCTAssertNotNil(model.fieldErrors[.funding])
        let acct = UUID()
        model.fundingAccountId = acct
        XCTAssertEqual(model.makeRequest()?.fundingAccountId, acct)

        model.contributionText = "-5"
        XCTAssertNil(model.makeRequest())
        XCTAssertNotNil(model.fieldErrors[.contribution])
    }

    func testEmptyInvestmentIsAllowed() throws {
        let model = AddInvestmentViewModel()
        model.kind = .etf
        model.name = "ETF"
        let r = try XCTUnwrap(model.makeRequest())
        XCTAssertEqual(r.initialContribution, 0)
        XCTAssertNil(r.currentValue)
    }

    func testWithdrawalCannotExceedValue() throws {
        let inv = try investment(value: 10_000)
        let model = InvestmentMoveViewModel(investment: inv, direction: .withdraw)
        model.accountId = UUID()
        model.amountText = "100.01"
        XCTAssertNil(model.makeRequest())
        XCTAssertNotNil(model.fieldErrors["amount"])
        model.amountText = "100"
        let r = try XCTUnwrap(model.makeRequest())
        XCTAssertEqual(r.amount, 10_000)
        XCTAssertNotNil(r.toAccountId)
        XCTAssertNil(r.fromAccountId)
    }

    func testContributionNeedsAccountAndPositiveAmount() throws {
        let model = InvestmentMoveViewModel(investment: try investment(), direction: .contribute)
        model.amountText = "0"
        XCTAssertNil(model.makeRequest())
        XCTAssertNotNil(model.fieldErrors["amount"])
        XCTAssertNotNil(model.fieldErrors["from_account_id"])
        model.amountText = "1,500"
        model.accountId = UUID()
        XCTAssertEqual(model.makeRequest()?.amount, 150_000)
        XCTAssertNotNil(model.makeRequest()?.fromAccountId)
    }

    func testValuationPreviewAndValidation() throws {
        let model = ValuationFormViewModel(investment: try investment(value: 2_100_000))
        model.valueText = "20,500"
        XCTAssertEqual(model.change, -50_000)
        XCTAssertEqual(model.makeRequest()?.value, 2_050_000)
        model.valueText = "0"
        XCTAssertEqual(model.makeRequest()?.value, 0, "an investment can be worth nothing")
        model.valueText = "-1"
        XCTAssertNil(model.makeRequest())
        XCTAssertNotNil(model.fieldErrors["value"])
    }
}
