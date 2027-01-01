import XCTest
@testable import Moneta

@MainActor
final class AddAccountViewModelTests: XCTestCase {
    func testKindValuesMatchBackendContract() {
        XCTAssertEqual(AccountKind.allCases.map(\.rawValue), ["mpesa", "bank", "cash"])
    }

    func testSuggestsNamesPerType() {
        let model = AddAccountViewModel()
        model.select(.mpesa)
        XCTAssertEqual(model.name, "M-Pesa")
        model.select(.cash)
        XCTAssertEqual(model.name, "Cash Wallet")
        model.select(.bank)
        XCTAssertEqual(model.name, "", "bank asks for the bank's name")
        XCTAssertEqual(model.nameLabel, "Bank name")
    }

    func testSuggestedNameIsEditableAndNotOverwritten() throws {
        let model = AddAccountViewModel()
        model.select(.mpesa)
        model.name = "M-Pesa Business"
        model.select(.cash)
        XCTAssertEqual(model.name, "M-Pesa Business")
        let request = try XCTUnwrap(model.makeRequest())
        XCTAssertEqual(request.name, "M-Pesa Business")
        XCTAssertEqual(request.kind, .cash)
    }

    func testRequiresTypeAndName() {
        let model = AddAccountViewModel()
        XCTAssertNil(model.makeRequest())
        XCTAssertNotNil(model.fieldErrors[.kind])
        XCTAssertNotNil(model.fieldErrors[.name])

        model.select(.bank)
        XCTAssertNil(model.makeRequest())
        XCTAssertEqual(model.fieldErrors[.name], "Enter your bank's name.")
    }

    func testBalanceIsParsedToMinorUnitsAndDatedToday() throws {
        let model = AddAccountViewModel()
        model.select(.bank)
        model.name = "  Equity Bank "
        model.balanceText = "12,500.50"
        let today = Date(timeIntervalSince1970: 1_798_000_000)
        let request = try XCTUnwrap(model.makeRequest(today: today))
        XCTAssertEqual(request.name, "Equity Bank")
        XCTAssertEqual(request.kind, .bank)
        XCTAssertEqual(request.openingBalance, 1_250_050)
        XCTAssertEqual(request.openingDate, LocalDate(date: today))
        XCTAssertEqual(request.currency, "KES")
        XCTAssertNil(request.institution)
    }

    func testEmptyOrZeroBalanceMeansZeroWithoutDate() throws {
        let model = AddAccountViewModel()
        model.select(.cash)
        var request = try XCTUnwrap(model.makeRequest())
        XCTAssertEqual(request.openingBalance, 0)
        XCTAssertNil(request.openingDate)
        model.balanceText = "0"
        request = try XCTUnwrap(model.makeRequest())
        XCTAssertEqual(request.openingBalance, 0)
    }

    func testRejectsInvalidBalances() {
        let model = AddAccountViewModel()
        model.select(.mpesa)
        for (text, message) in [("-50", "The balance can't be negative."),
                                ("10.555", "Use at most 2 decimal places."),
                                ("abc", "Enter an amount like 1,500 or 1500.50.")] {
            model.balanceText = text
            XCTAssertNil(model.makeRequest(), text)
            XCTAssertEqual(model.fieldErrors[.balance], message, text)
        }
    }

    func testRejectsOverlongName() {
        let model = AddAccountViewModel()
        model.select(.cash)
        model.name = String(repeating: "a", count: 101)
        XCTAssertNil(model.makeRequest())
        XCTAssertNotNil(model.fieldErrors[.name])
    }
}
