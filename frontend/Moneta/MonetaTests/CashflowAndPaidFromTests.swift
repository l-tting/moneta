import XCTest
@testable import Moneta

/// "Paid from" selection rules (expenses and bill payments) and the Cashflow
/// summary's integer share calculation.
@MainActor
final class CashflowAndPaidFromTests: XCTestCase {
    private func account(_ name: String, _ kind: AccountKind) -> Account {
        Account(id: UUID(), name: name, kind: kind, institution: nil, currency: "KES", balance: 0,
                status: .active, archivedAt: nil, sortOrder: 0, createdAt: Date(), updatedAt: Date(), version: 1)
    }

    func testPaidFromIsPreselectedOnlyForASingleAccount() {
        XCTAssertNil(TransactionFormViewModel.defaultPaidFrom([]))
        let only = account("M-Pesa", .mpesa)
        XCTAssertEqual(TransactionFormViewModel.defaultPaidFrom([only]), only.id)
        let several = [account("M-Pesa", .mpesa), account("Equity", .bank), account("Wallet", .cash)]
        XCTAssertNil(TransactionFormViewModel.defaultPaidFrom(several), "with several accounts the user must choose")
    }

    func testExpenseNeedsAPaidFromAccount() {
        let model = TransactionFormViewModel(mode: .create(.expense))
        model.amountText = "450"
        model.categoryId = UUID()
        XCTAssertFalse(model.canSubmit)
        XCTAssertEqual(model.missingHint, "Choose the account you paid from.")
        XCTAssertNil(model.validate())
        XCTAssertEqual(model.fieldErrors["account_id"], "Choose the account you paid from.")
        model.accountId = UUID()
        XCTAssertTrue(model.canSubmit)
    }

    func testIncomeMessageUnchanged() {
        let model = TransactionFormViewModel(mode: .create(.income))
        model.amountText = "450"
        model.categoryId = UUID()
        XCTAssertEqual(model.missingHint, "Choose an account.")
    }

    /// Recurring mode shows the same Paid from field; it is required and
    /// becomes the schedule's default account (D42). Nothing is posted.
    func testRecurringScheduleRequiresAndSavesPaidFrom() throws {
        let model = TransactionFormViewModel(mode: .create(.expense))
        model.expenseKind = .recurring
        model.descriptionText = "Netflix"
        model.amountText = "1,100"
        model.categoryId = UUID()
        XCTAssertFalse(model.canSubmit)
        XCTAssertEqual(model.missingHint, "Choose the account you'll pay it from.")
        let bank = UUID()
        model.accountId = bank
        XCTAssertTrue(model.canSubmit)
        model.syncRecurring()
        let request = try XCTUnwrap(model.recurring.makeCreateRequest())
        XCTAssertEqual(request.defaultAccountId, bank)
        let json = String(decoding: try JSONCoding.makeEncoder().encode(request), as: UTF8.self)
        XCTAssertTrue(json.contains("\"default_account_id\":\"\(bank.uuidString)\""), json)
    }

    func testSwitchingModesKeepsThePaidFromChoice() {
        let model = TransactionFormViewModel(mode: .create(.expense))
        let mpesa = UUID()
        model.accountId = mpesa
        model.expenseKind = .recurring
        XCTAssertEqual(model.accountId, mpesa)
        model.expenseKind = .oneOff
        XCTAssertEqual(model.accountId, mpesa)
    }

    func testEditSendsDefaultAccountOnlyWhenChanged() throws {
        let bank = UUID(), mpesa = UUID()
        let json = """
        {"id":"\(UUID())","name":"Internet","amount":300000,"currency":"KES","category_id":"\(UUID())",
         "frequency":"monthly","due_day":10,"start_month":"2026-12","status":"active","paused_at":null,
         "removed_at":null,"notes":null,"reminders_enabled":true,"reminder_days":[7,3],
         "default_account_id":"\(bank)","next_payment":null,
         "created_at":"2026-12-01T00:00:00Z","updated_at":"2026-12-01T00:00:00Z","version":3}
        """
        let expense = try JSONCoding.makeDecoder().decode(RecurringExpense.self, from: Data(json.utf8))
        XCTAssertEqual(expense.defaultAccountId, bank)
        let form = RecurringFormViewModel(expense: expense)
        XCTAssertEqual(form.defaultAccountId, bank, "edit starts at the saved default")
        let unchanged = try XCTUnwrap(form.makeUpdateRequest())
        let body1 = String(decoding: try JSONCoding.makeEncoder().encode(unchanged), as: UTF8.self)
        XCTAssertFalse(body1.contains("default_account_id"), body1)
        form.defaultAccountId = mpesa
        let changed = try XCTUnwrap(form.makeUpdateRequest())
        XCTAssertEqual(changed.defaultAccountId, mpesa)
        form.defaultAccountId = nil
        XCTAssertNil(form.makeUpdateRequest(), "an account is required")
        XCTAssertEqual(form.fieldErrors[.account], "Choose the account you'll pay it from.")
    }

    func testMarkAsPaidPreselectsTheSavedDefault() throws {
        let mpesa = account("M-Pesa", .mpesa), bank = account("Equity", .bank), cash = account("Wallet", .cash)
        func payment(defaultAccount: UUID?) throws -> RecurringPayment {
            var json = RecurringTests.paymentJSON
            if let defaultAccount {
                json = json.replacingOccurrences(of: "\"version\":1}", with: "\"version\":1,\"default_account_id\":\"\(defaultAccount)\"}")
            }
            return try JSONCoding.makeDecoder().decode(RecurringPayment.self, from: Data(json.utf8))
        }
        let withDefault = PayRecurringViewModel(payment: try payment(defaultAccount: bank.id))
        withDefault.applyDefaultAccount([mpesa, bank, cash])
        XCTAssertEqual(withDefault.accountId, bank.id, "the bill's default is preselected")
        XCTAssertTrue(withDefault.usesSavedDefault)
        withDefault.accountId = cash.id // changed for this payment only
        XCTAssertEqual(withDefault.makeRequest(today: LocalDate(year: 2027, month: 1, day: 10))?.accountId, cash.id)

        let archivedDefault = PayRecurringViewModel(payment: try payment(defaultAccount: UUID()))
        archivedDefault.applyDefaultAccount([mpesa, bank])
        XCTAssertNil(archivedDefault.accountId, "a default that's no longer active isn't used")
        let none = PayRecurringViewModel(payment: try payment(defaultAccount: nil))
        none.applyDefaultAccount([mpesa])
        XCTAssertEqual(none.accountId, mpesa.id, "single account")
    }

    func testBillPaymentNeedsAPaidFromAccount() throws {
        let payment = try JSONCoding.makeDecoder().decode(RecurringPayment.self,
                                                          from: Data(RecurringTests.paymentJSON.utf8))
        let pay = PayRecurringViewModel(payment: payment)
        XCTAssertNil(pay.makeRequest(today: LocalDate(year: 2027, month: 1, day: 10)))
        XCTAssertEqual(pay.fieldErrors["account_id"], "Choose the account you paid from.")
        let bank = UUID()
        pay.accountId = bank
        XCTAssertEqual(pay.makeRequest(today: LocalDate(year: 2027, month: 1, day: 10))?.accountId, bank)
    }

    func testSpentShareUsesIntegers() {
        XCTAssertNil(CashflowViewModel.spentShare(income: 0, expenses: 500))
        XCTAssertEqual(CashflowViewModel.spentShare(income: 1_000_00, expenses: 333_33), 33)
        XCTAssertEqual(CashflowViewModel.spentShare(income: 1_000_00, expenses: 1_500_00), 150)
        XCTAssertNil(CashflowViewModel.spentShare(income: 100, expenses: .max), "overflow is not shown")
    }
}
