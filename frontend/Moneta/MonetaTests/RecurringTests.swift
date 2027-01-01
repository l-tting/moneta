import XCTest
@testable import Moneta

@MainActor
final class RecurringTests: XCTestCase {
    private let decoder = JSONCoding.makeDecoder()

    static let paymentJSON = """
    {"id":"0193f0a4-7777-7000-8000-000000000007","recurring_expense_id":"0193f0a4-8888-7000-8000-000000000008",
     "name":"Netflix","month":"2027-01","due_date":"2027-01-04","expected_amount":110000,"currency":"KES",
     "category_id":"0193f0a4-4444-7000-8000-000000000004","status":"overdue","paid_amount":null,
     "payment_date":null,"account_id":null,"transaction_id":null,"version":1}
    """

    private func payment() throws -> RecurringPayment {
        try decoder.decode(RecurringPayment.self, from: Data(Self.paymentJSON.utf8))
    }

    func testDecodesMonthAndDetail() throws {
        let month = """
        {"month":"2027-01","currency":"KES","today":"2027-01-10",
         "totals":{"expected":110000,"paid":0,"pending":0,"overdue":110000},"payments":[\(Self.paymentJSON)]}
        """
        let m = try decoder.decode(RecurringMonth.self, from: Data(month.utf8))
        XCTAssertEqual(m.payments.first?.status, .overdue)
        XCTAssertEqual(m.totals.expected, m.totals.paid + m.totals.pending + m.totals.overdue)

        let detail = """
        {"id":"0193f0a4-8888-7000-8000-000000000008","name":"Netflix","amount":110000,"currency":"KES",
         "category_id":"0193f0a4-4444-7000-8000-000000000004","frequency":"monthly","due_day":4,"start_month":"2026-12",
         "status":"active","paused_at":null,"removed_at":null,"notes":null,"reminders_enabled":true,"reminder_days":[7,3],
         "next_payment":{"id":"0193f0a4-7777-7000-8000-000000000007","due_date":"2027-01-04","expected_amount":110000,"status":"overdue"},
         "created_at":"2026-12-26T10:00:00Z","updated_at":"2026-12-26T10:00:00Z","version":1,
         "payments":[\(Self.paymentJSON)]}
        """
        let d = try decoder.decode(RecurringExpenseDetail.self, from: Data(detail.utf8))
        XCTAssertEqual(d.expense.dueDay, 4)
        XCTAssertTrue(d.expense.remindersEnabled)
        XCTAssertEqual(d.expense.nextPayment?.status, .overdue)
        XCTAssertEqual(d.payments.count, 1)
    }

    func testDueDatesClampToMonthEndAndLeapYears() {
        let due = RecurringFormViewModel.dueDate
        XCTAssertEqual(due(YearMonth(year: 2027, month: 2), 31), LocalDate(year: 2027, month: 2, day: 28))
        XCTAssertEqual(due(YearMonth(year: 2028, month: 2), 31), LocalDate(year: 2028, month: 2, day: 29))
        XCTAssertEqual(due(YearMonth(year: 2027, month: 4), 31), LocalDate(year: 2027, month: 4, day: 30))
        XCTAssertEqual(due(YearMonth(year: 2027, month: 1), 4), LocalDate(year: 2027, month: 1, day: 4))
    }

    func testDefaultFirstMonthMatchesServerRule() {
        let today = LocalDate(year: 2026, month: 12, day: 26)
        XCTAssertEqual(RecurringFormViewModel.defaultFirstMonth(today: today, dueDay: 4), YearMonth(year: 2027, month: 1))
        XCTAssertEqual(RecurringFormViewModel.defaultFirstMonth(today: today, dueDay: 26), YearMonth(year: 2026, month: 12))
        XCTAssertEqual(RecurringFormViewModel.defaultFirstMonth(today: LocalDate(year: 2027, month: 2, day: 28), dueDay: 31),
                       YearMonth(year: 2027, month: 2), "due on the clamped last day, which is today")
        // Changing the due day moves the default until the user picks a month.
        let m = RecurringFormViewModel(expense: nil, today: today)
        m.dueDay = 30
        XCTAssertEqual(m.firstMonth, YearMonth(year: 2026, month: 12))
        m.chooseFirstMonth(YearMonth(year: 2026, month: 10))
        m.dueDay = 1
        XCTAssertEqual(m.firstMonth, YearMonth(year: 2026, month: 10))
    }

    func testFormValidationAndRequest() throws {
        let m = RecurringFormViewModel(expense: nil, today: LocalDate(year: 2026, month: 12, day: 26))
        XCTAssertNil(m.makeCreateRequest())
        XCTAssertNotNil(m.fieldErrors[.name])
        XCTAssertNotNil(m.fieldErrors[.amount])
        XCTAssertNotNil(m.fieldErrors[.category])
        XCTAssertNotNil(m.fieldErrors[.account], "Paid from is required (D42)")
        m.name = " Netflix "
        m.amountText = "1,100"
        m.categoryId = UUID()
        m.dueDay = 4
        m.defaultAccountId = UUID()
        let r = try XCTUnwrap(m.makeCreateRequest())
        XCTAssertEqual(r.name, "Netflix")
        XCTAssertEqual(r.amount, 110_000)
        XCTAssertEqual(r.dueDay, 4)
        XCTAssertEqual(r.firstMonth, "2027-01")
        XCTAssertEqual(r.frequency, .monthly)
        let json = String(decoding: try JSONCoding.makeEncoder().encode(r), as: UTF8.self)
        XCTAssertTrue(json.contains("\"due_day\":4") && json.contains("\"first_month\":\"2027-01\""), json)
    }

    func testPayRequestSendsAmountOnlyWhenChanged() throws {
        let m = PayRecurringViewModel(payment: try payment())
        XCTAssertNil(m.makeRequest(), "an account is required")
        XCTAssertNotNil(m.fieldErrors["account_id"])
        m.accountId = UUID()
        XCTAssertNil(try XCTUnwrap(m.makeRequest()).amount, "expected amount is the default")
        m.amountText = "1,200"
        XCTAssertEqual(m.makeRequest()?.amount, 120_000)
        m.amountText = "0"
        XCTAssertNil(m.makeRequest())
    }

    func testDueText() throws {
        let p = try payment()
        XCTAssertEqual(RecurringText.due(p, today: LocalDate(year: 2027, month: 1, day: 10)), "6 days overdue")
        XCTAssertEqual(RecurringText.ordinal(4), "4th")
        XCTAssertEqual(RecurringText.schedule(31), "Due on the 31st of every month")
    }

    func testExpenseFormOffersRecurringOnlyForNewExpenses() {
        XCTAssertTrue(TransactionFormViewModel(mode: .create(.expense)).offersRecurring)
        XCTAssertFalse(TransactionFormViewModel(mode: .create(.income)).offersRecurring)
        XCTAssertFalse(TransactionFormViewModel(mode: .create(.transfer)).offersRecurring)
        let one = TransactionFormViewModel(mode: .create(.expense))
        XCTAssertEqual(one.expenseKind, .oneOff, "one-off is the default")
        XCTAssertFalse(one.isRecurring)
    }

    func testRecurringModeBuildsScheduleFromSharedFields() throws {
        let m = TransactionFormViewModel(mode: .create(.expense))
        m.expenseKind = .recurring
        m.descriptionText = " Netflix "
        m.amountText = "1,100"
        m.categoryId = UUID()
        m.recurring.dueDay = 4
        m.recurring.remind7 = false
        m.accountId = UUID()
        m.syncRecurring()
        let r = try XCTUnwrap(m.recurring.makeCreateRequest())
        XCTAssertEqual(r.name, "Netflix")
        XCTAssertEqual(r.amount, 110_000)
        XCTAssertEqual(r.dueDay, 4)
        XCTAssertEqual(r.reminderDays, [3])
        m.recurring.remind3 = false
        XCTAssertEqual(m.recurring.makeCreateRequest()?.reminderDays, [], "neither reminder")
        m.recurring.remind7 = true
        m.recurring.remind3 = true
        XCTAssertEqual(m.recurring.makeCreateRequest()?.reminderDays, [7, 3])
        let json = String(decoding: try JSONCoding.makeEncoder().encode(m.recurring.makeCreateRequest()!), as: UTF8.self)
        XCTAssertTrue(json.contains("\"reminder_days\":[7,3]"), json)
    }

    func testRecurringModeRequiresNameAmountAndCategory() {
        let m = TransactionFormViewModel(mode: .create(.expense))
        m.expenseKind = .recurring
        m.syncRecurring()
        XCTAssertNil(m.recurring.makeCreateRequest())
        XCTAssertNotNil(m.recurring.fieldErrors[.name])
        XCTAssertNotNil(m.recurring.fieldErrors[.amount])
        XCTAssertNotNil(m.recurring.fieldErrors[.category])
    }

    func testNextReminderSkipsPastDates() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Africa/Nairobi")!
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: 10))!
        let m = RecurringFormViewModel(expense: nil, today: LocalDate(year: 2026, month: 12, day: 26))
        m.dueDay = 26 // due today: this month's reminders (19th, 23rd) have passed
        XCTAssertEqual(m.nextReminder(daysBefore: 7, now: now, calendar: cal),
                       cal.date(from: DateComponents(year: 2027, month: 1, day: 19)))
        XCTAssertEqual(m.nextReminder(daysBefore: 3, now: now, calendar: cal),
                       cal.date(from: DateComponents(year: 2027, month: 1, day: 23)))
        m.dueDay = 31 // due on the 31st: reminders on the 24th and 28th are still ahead
        XCTAssertEqual(m.nextReminder(daysBefore: 3, now: now, calendar: cal),
                       cal.date(from: DateComponents(year: 2026, month: 12, day: 28)))
    }

    func testTransferCanSubmitRequiresTwoDifferentAccounts() {
        let m = TransactionFormViewModel(mode: .create(.transfer))
        let a = UUID(), b = UUID()
        m.amountText = "1,000"
        XCTAssertFalse(m.canSubmit)
        XCTAssertEqual(m.missingHint, "Choose both accounts.")
        m.fromAccountId = a
        m.toAccountId = a
        XCTAssertFalse(m.canSubmit, "same account on both sides")
        XCTAssertEqual(m.missingHint, "Choose two different accounts.")
        m.toAccountId = b
        XCTAssertTrue(m.canSubmit)
        m.swapAccounts()
        XCTAssertEqual(m.fromAccountId, b)
        XCTAssertEqual(m.toAccountId, a)
        XCTAssertTrue(m.canSubmit)
        m.amountText = "0"
        XCTAssertFalse(m.canSubmit)
        XCTAssertEqual(m.missingHint, "Enter an amount.")
    }

    func testIncomeAndExpenseCanSubmit() {
        for type in [NewTransactionType.income, .expense] {
            let m = TransactionFormViewModel(mode: .create(type))
            m.amountText = "250.50"
            XCTAssertFalse(m.canSubmit)
            XCTAssertEqual(m.missingHint, type == .expense ? "Choose the account you paid from." : "Choose an account.")
            m.accountId = UUID()
            XCTAssertEqual(m.missingHint, "Choose a category.")
            m.categoryId = UUID()
            XCTAssertTrue(m.canSubmit, "\(type)")
            XCTAssertNil(m.missingHint)
        }
    }

    /// A schedule has no date to choose, but since D42 it needs the account
    /// it'll be paid from (saved as its default; nothing is posted).
    func testRecurringNeedsAccountButNoDate() {
        let m = TransactionFormViewModel(mode: .create(.expense))
        m.expenseKind = .recurring
        m.amountText = "1,100"
        m.categoryId = UUID()
        XCTAssertFalse(m.canSubmit)
        XCTAssertEqual(m.missingHint, "Give it a name.")
        m.descriptionText = "Netflix"
        XCTAssertFalse(m.canSubmit)
        XCTAssertEqual(m.missingHint, "Choose the account you'll pay it from.")
        m.accountId = UUID()
        XCTAssertTrue(m.canSubmit)
        m.expenseKind = .oneOff
        XCTAssertTrue(m.canSubmit, "the same account serves the one-off")
    }

    func testHistoryIsPreviousMonthsOnly() throws {
        let json = { (id: String, month: String, status: String) in """
        {"id":"\(id)","recurring_expense_id":"0193f0a4-8888-7000-8000-000000000008","name":"Netflix","month":"\(month)",
         "due_date":"\(month)-04","expected_amount":110000,"currency":"KES","category_id":"0193f0a4-4444-7000-8000-000000000004",
         "status":"\(status)","paid_amount":null,"payment_date":null,"account_id":null,"transaction_id":null,"version":1}
        """ }
        let detail = """
        {"id":"0193f0a4-8888-7000-8000-000000000008","name":"Netflix","amount":110000,"currency":"KES",
         "category_id":"0193f0a4-4444-7000-8000-000000000004","frequency":"monthly","due_day":4,"start_month":"2026-11",
         "status":"active","paused_at":null,"removed_at":null,"notes":null,"reminders_enabled":true,"reminder_days":[7,3],
         "next_payment":null,"created_at":"2026-12-26T10:00:00Z","updated_at":"2026-12-26T10:00:00Z","version":1,
         "payments":[\(json("0193f0a4-0000-7000-8000-000000000003", "2027-01", "pending")),
                     \(json("0193f0a4-0000-7000-8000-000000000002", "2026-12", "overdue")),
                     \(json("0193f0a4-0000-7000-8000-000000000001", "2026-11", "overdue"))]}
        """
        let m = RecurringDetailViewModel(expenseID: UUID(), month: YearMonth(year: 2026, month: 12))
        m.detail = try JSONCoding.makeDecoder().decode(RecurringExpenseDetail.self, from: Data(detail.utf8))
        XCTAssertEqual(m.selected?.month, "2026-12")
        XCTAssertEqual(m.history.map(\.month), ["2026-11"], "upcoming months aren't history")
        XCTAssertEqual(m.unpaid.count, 3)
    }
}
