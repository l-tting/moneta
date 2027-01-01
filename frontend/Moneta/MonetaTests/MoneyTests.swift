import XCTest
@testable import Moneta

final class MoneyTests: XCTestCase {
    func testParsesWholeAndFractionalAmountsExactly() throws {
        XCTAssertEqual(try MoneyFormatter.parse("1500"), 150_000)
        XCTAssertEqual(try MoneyFormatter.parse("0.1"), 10)
        XCTAssertEqual(try MoneyFormatter.parse("0.01"), 1)
        XCTAssertEqual(try MoneyFormatter.parse(".5"), 50)
        XCTAssertEqual(try MoneyFormatter.parse("1,000.50"), 100_050)
        XCTAssertEqual(try MoneyFormatter.parse(" KES 2,500 "), 250_000)
        XCTAssertEqual(try MoneyFormatter.parse("0"), 0)
        XCTAssertEqual(try MoneyFormatter.parse("007.10"), 710)
        // A value that is inexact in binary floating point stays exact.
        XCTAssertEqual(try MoneyFormatter.parse("0.29"), 29)
        XCTAssertEqual(try MoneyFormatter.parse("1234567.89"), 123_456_789)
    }

    func testRejectsInvalidInput() {
        XCTAssertThrowsError(try MoneyFormatter.parse("")) { XCTAssertEqual($0 as? MoneyParseError, .empty) }
        XCTAssertThrowsError(try MoneyFormatter.parse("1.005")) { XCTAssertEqual($0 as? MoneyParseError, .tooManyDecimals) }
        XCTAssertThrowsError(try MoneyFormatter.parse("-5")) { XCTAssertEqual($0 as? MoneyParseError, .negative) }
        XCTAssertThrowsError(try MoneyFormatter.parse("12a")) { XCTAssertEqual($0 as? MoneyParseError, .invalidCharacters) }
        XCTAssertThrowsError(try MoneyFormatter.parse("1.2.3")) { XCTAssertEqual($0 as? MoneyParseError, .invalidCharacters) }
        XCTAssertThrowsError(try MoneyFormatter.parse(".")) { XCTAssertEqual($0 as? MoneyParseError, .invalidCharacters) }
        XCTAssertThrowsError(try MoneyFormatter.parse("1e5")) { XCTAssertEqual($0 as? MoneyParseError, .invalidCharacters) }
        XCTAssertThrowsError(try MoneyFormatter.parse("99999999999999999")) { XCTAssertEqual($0 as? MoneyParseError, .tooLarge) }
    }

    func testFormatsWithGroupingAndTwoDecimals() {
        XCTAssertEqual(MoneyFormatter.format(150_000), "KES 1,500.00")
        XCTAssertEqual(MoneyFormatter.format(5), "KES 0.05")
        XCTAssertEqual(MoneyFormatter.format(0), "KES 0.00")
        XCTAssertEqual(MoneyFormatter.format(-123_456_789), "-KES 1,234,567.89")
        XCTAssertEqual(MoneyFormatter.format(100_000_000, showCurrency: false), "1,000,000.00")
        XCTAssertEqual(MoneyFormatter.format(Int64.min).hasPrefix("-KES "), true)
    }

    func testEditableTextRoundTrips() throws {
        for value: Int64 in [0, 1, 10, 99, 150_000, 123_456_789] {
            XCTAssertEqual(try MoneyFormatter.parse(MoneyFormatter.editableText(value)), value)
        }
    }

    func testLocalDateAndMonth() {
        XCTAssertEqual(LocalDate(string: "2026-12-05")?.description, "2026-12-05")
        XCTAssertNil(LocalDate(string: "2026-13-01"))
        XCTAssertNil(LocalDate(string: "26-1-1"))
        XCTAssertEqual(YearMonth(year: 2026, month: 12).adding(months: 1).description, "2027-01")
        XCTAssertEqual(YearMonth(year: 2026, month: 1).adding(months: -1).description, "2025-12")
        XCTAssertTrue(LocalDate(year: 2026, month: 1, day: 31) < LocalDate(year: 2026, month: 2, day: 1))
    }

    func testIdempotencyKeyIsReusedOnlyForTheSamePayload() {
        var keys = IdempotencyKeys<CreateTransactionRequest>()
        let a = CreateTransactionRequest(type: .expense, amount: 100)
        let first = keys.key(for: a)
        XCTAssertEqual(keys.key(for: a), first, "a retry of the same submission must reuse the key")
        let b = CreateTransactionRequest(type: .expense, amount: 200)
        XCTAssertNotEqual(keys.key(for: b), first, "a changed submission is a new action")
    }

    @MainActor
    func testTransactionFormValidation() {
        let model = TransactionFormViewModel(mode: .create(.transfer))
        model.amountText = "100"
        let id = UUID()
        model.fromAccountId = id
        model.toAccountId = id
        XCTAssertNil(model.validate())
        XCTAssertNotNil(model.fieldErrors["to_account_id"])

        model.toAccountId = UUID()
        model.feeText = "1.555"
        XCTAssertNil(model.validate())
        XCTAssertNotNil(model.fieldErrors["fee_amount"])

        model.feeText = "30"
        let parsed = model.validate()
        XCTAssertEqual(parsed?.amount, 10_000)
        XCTAssertEqual(parsed?.fee, 3_000)
        let request = model.makeCreateRequest(amount: 10_000, fee: 3_000)
        XCTAssertEqual(request?.type, .transfer)
        XCTAssertEqual(request?.feeAmount, 3_000)
        XCTAssertNil(request?.accountId)
    }

    @MainActor
    func testFutureDateIsRejected() {
        let model = TransactionFormViewModel(mode: .create(.expense))
        model.amountText = "10"
        model.accountId = UUID()
        model.categoryId = UUID()
        model.date = Date().addingTimeInterval(3 * 86_400)
        XCTAssertNil(model.validate())
        XCTAssertNotNil(model.fieldErrors["transaction_date"])
    }
}
