import XCTest
@testable import Moneta

final class AmountInputTests: XCTestCase {
    private let en = Locale(identifier: "en_KE")
    private let de = Locale(identifier: "de_DE") // decimal comma

    private func clean(_ s: String, _ currency: String = "KES", _ locale: Locale? = nil) -> String {
        AmountInput.sanitize(s, currency: currency, locale: locale ?? en)
    }

    func testDecimalEntry() {
        XCTAssertEqual(clean("1500.50"), "1500.50")
        XCTAssertEqual(clean("0.5"), "0.5")
        XCTAssertEqual(clean(".5"), "0.5")
        XCTAssertEqual(clean("12."), "12.", "a trailing point stays while typing")
        XCTAssertEqual(clean("12.505"), "12.50", "no more decimals than the currency allows")
        XCTAssertEqual(clean("1.2.3"), "1.23", "only one decimal point")
    }

    func testEmptyAndZero() {
        XCTAssertEqual(clean(""), "")
        XCTAssertEqual(clean("0"), "0")
        XCTAssertEqual(clean("000"), "0")
        XCTAssertEqual(clean("0007"), "7")
        XCTAssertEqual(clean("0.00"), "0.00")
        XCTAssertEqual(try MoneyFormatter.parse(clean("0")), 0)
    }

    func testRejectsInvalidCharacters() {
        XCTAssertEqual(clean("abc12"), "12")
        XCTAssertEqual(clean("-50"), "50", "amounts are entered as positive numbers")
        XCTAssertEqual(clean("KES 1,500"), "1500", "pasted text with grouping")
        XCTAssertEqual(clean("1 500"), "1500")
        XCTAssertEqual(clean("1e5"), "15")
    }

    func testLocaleDecimalComma() {
        XCTAssertEqual(clean("12,50", "KES", de), "12.50", "a decimal comma becomes the app's point")
        XCTAssertEqual(clean("12.50", "KES", de), "12.50")
        XCTAssertEqual(clean("12,50", "KES", en), "1250", "in a point locale a comma is grouping")
    }

    func testCurrencyPrecision() {
        XCTAssertEqual(clean("12.5", "UGX"), "12", "zero-decimal currency: no fraction")
        XCTAssertEqual(clean("12.5", "USD"), "12.5")
        XCTAssertEqual(try MoneyFormatter.parse(clean("1,250.75", "USD"), currency: "USD"), 125_075)
    }

    func testLargeAmounts() {
        XCTAssertEqual(clean("123456789012345678901"), "1234567890123456", "at most 16 whole digits")
        XCTAssertEqual(try MoneyFormatter.parse(clean("9999999999999.99")), 999_999_999_999_999)
        XCTAssertThrowsError(try MoneyFormatter.parse(clean("9999999999999999")), "the existing limit still applies")
        XCTAssertGreaterThan(AmountInput.heroFontSize(for: "1"), AmountInput.heroFontSize(for: "1,234,567,890.00"))
    }

    func testDisplayGroupingKeepsValue() {
        XCTAssertEqual(AmountInput.grouped("1500.5"), "1,500.5")
        XCTAssertEqual(AmountInput.grouped("1234567"), "1,234,567")
        XCTAssertEqual(AmountInput.grouped("999"), "999")
        XCTAssertEqual(AmountInput.grouped("0.50"), "0.50")
        XCTAssertEqual(AmountInput.grouped("12."), "12.")
        XCTAssertEqual(AmountInput.grouped(""), "")
        for raw in ["0", "7", "1500", "1500.5", "1234567.89", "1000000000000.00"] {
            let shown = AmountInput.grouped(raw)
            XCTAssertEqual(AmountInput.ungrouped(shown), raw, "editing gets the raw text back")
            XCTAssertEqual(try MoneyFormatter.parse(shown), try MoneyFormatter.parse(raw), "grouping never changes the amount")
        }
    }

    func testEditingAnExistingAmount() throws {
        let text = MoneyFormatter.editableText(110_000, currency: "KES") // "1100.00"
        let shown = AmountInput.grouped(text)
        XCTAssertEqual(shown, "1,100.00")
        XCTAssertEqual(try MoneyFormatter.parse(shown), 110_000)
        XCTAssertEqual(clean(AmountInput.ungrouped(shown) + "5"), "1100.00", "precision is enforced while editing")
    }

    @MainActor
    func testFormValidationUnchanged() {
        let m = TransactionFormViewModel(mode: .create(.expense))
        m.accountId = UUID()
        m.categoryId = UUID()
        m.amountText = AmountInput.grouped("0")
        XCTAssertNil(m.validate(), "zero is rejected as before")
        XCTAssertNotNil(m.fieldErrors["amount"])
        m.amountText = AmountInput.grouped("2500.75")
        XCTAssertEqual(m.validate()?.amount, 250_075)
        m.amountText = ""
        XCTAssertNil(m.validate())
    }
}
