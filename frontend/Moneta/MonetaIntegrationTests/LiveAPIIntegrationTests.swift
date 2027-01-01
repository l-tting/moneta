import UserNotifications
import XCTest
@testable import Moneta

/// End-to-end tests against a running Moneta API. Skipped unless MONETA_API_URL
/// is set, e.g.:
///
///   TEST_RUNNER_MONETA_API_URL=http://127.0.0.1:8090 xcodebuild test \
///     -project frontend/Moneta/Moneta.xcodeproj -scheme Moneta \
///     -destination 'platform=iOS Simulator,name=Iphone 14pro' -only-testing:MonetaIntegrationTests
///
/// Each run registers a fresh user, so it never touches existing data.
final class LiveAPIIntegrationTests: XCTestCase {
    private var api: MonetaAPI!
    private var client: APIClient!

    override func setUp() async throws {
        let raw = ProcessInfo.processInfo.environment["MONETA_API_URL"] ?? ""
        try XCTSkipIf(raw.isEmpty || raw.hasPrefix("$("), "MONETA_API_URL not set; skipping live API tests")
        let base = try XCTUnwrap(URL(string: raw))
        client = APIClient(tokenStore: InMemoryTokenStore(), baseURL: { base })
        api = MonetaAPI(client: client)
    }

    private func register() async throws -> AuthResponse {
        let email = "ios-it-\(UUID().uuidString.prefix(8).lowercased())@example.com"
        let auth = try await api.register(RegisterRequest(email: email, password: "correct horse battery",
                                                          displayName: "iOS Integration", deviceName: "XCTest",
                                                          installationId: UUID()))
        await client.storeTokens(from: auth)
        XCTAssertEqual(auth.user.email, email)
        XCTAssertEqual(auth.user.baseCurrency, "KES")
        return auth
    }

    private func balance(_ id: UUID) async throws -> Int64 { try await api.account(id).balance }

    private func key() -> String { UUID().uuidString.lowercased() }

    /// The simplified "Add account" screen: one of each type, built by the
    /// same view model the UI uses, reaches the real API with correct balances.
    @MainActor
    func testAddAccountScreenCreatesAllThreeTypes() async throws {
        _ = try await register()

        func add(_ kind: AccountKind, name: String?, balance: String) async throws -> Account {
            let model = AddAccountViewModel()
            model.select(kind)
            if let name { model.name = name } // edit the suggestion (or type the bank's name)
            model.balanceText = balance
            let account = try await model.submit(api: api)
            XCTAssertNil(model.errorMessage)
            return try XCTUnwrap(account, "\(kind) was not created: \(model.fieldErrors)")
        }

        let mpesa = try await add(.mpesa, name: nil, balance: "2,500.50")
        let bank = try await add(.bank, name: "Equity Bank", balance: "100000")
        let cash = try await add(.cash, name: "Cash Wallet (home)", balance: "")

        XCTAssertEqual(mpesa.name, "M-Pesa")
        XCTAssertEqual(mpesa.kind, .mpesa)
        XCTAssertEqual(mpesa.balance, 250_050)
        XCTAssertEqual(bank.name, "Equity Bank")
        XCTAssertEqual(bank.kind, .bank)
        XCTAssertEqual(bank.balance, 10_000_000)
        XCTAssertEqual(cash.name, "Cash Wallet (home)")
        XCTAssertEqual(cash.kind, .cash)
        XCTAssertEqual(cash.balance, 0)
        XCTAssertTrue([mpesa, bank, cash].allSatisfy { $0.currency == "KES" })

        // The accounts list (what the Accounts screen shows) and the dashboard agree.
        let listed = Dictionary(uniqueKeysWithValues: try await api.accounts().map { ($0.id, $0.balance) })
        XCTAssertEqual(listed, [mpesa.id: 250_050, bank.id: 10_000_000, cash.id: 0])
        let dashboard = try await api.dashboard(month: nil)
        XCTAssertEqual(dashboard.totalBalance, 10_250_050)
        XCTAssertEqual(dashboard.monthlyIncome, 0, "opening balances are not income")

        // Validation stops a bad request before it reaches the API.
        let invalid = AddAccountViewModel()
        invalid.select(.bank)
        invalid.balanceText = "-5"
        let rejected = try await invalid.submit(api: api)
        XCTAssertNil(rejected)
        XCTAssertNotNil(invalid.fieldErrors[.name])
        XCTAssertNotNil(invalid.fieldErrors[.balance])
        let count = try await api.accounts().count
        XCTAssertEqual(count, 3)
    }

    /// Investments end to end through the same view models the screens use:
    /// every type, contributions, withdrawals, valuations, net worth and
    /// available to spend, and a reversal that keeps history.
    @MainActor
    func testInvestmentsLiveFlow() async throws {
        _ = try await register()
        var bankReq = CreateAccountRequest(name: "Equity", kind: .bank)
        bankReq.openingBalance = 10_000_000 // KES 100,000
        let bank = try await api.createAccount(bankReq, idempotencyKey: key())

        func add(_ kind: InvestmentKind, _ name: String, invested: String, value: String = "",
                 from account: UUID? = nil) async throws -> Investment {
            let m = AddInvestmentViewModel()
            m.kind = kind
            m.name = name
            m.contributionText = invested
            m.currentValueText = value
            if let account { m.source = .fromAccount; m.fundingAccountId = account }
            let inv = try await m.submit(api: api)
            return try XCTUnwrap(inv, "\(kind): \(m.fieldErrors) \(m.errorMessage ?? "")")
        }

        let mmf = try await add(.mmf, "CIC MMF", invested: "20,000", from: bank.id)
        let tbill = try await add(.treasuryBill, "91-day T-Bill", invested: "50,000", value: "51,000")
        _ = try await add(.treasuryBond, "IFB 2032", invested: "100000")
        let stock = try await add(.stock, "Safaricom", invested: "30,000", value: "24,000")
        _ = try await add(.etf, "S&P 500 ETF", invested: "")
        _ = try await add(.otherInvestment, "Chama", invested: "5,000")
        XCTAssertEqual(tbill.gainLoss, 100_000)
        XCTAssertEqual(stock.gainLoss, -600_000)
        let bankAfterFunding = try await balance(bank.id)
        XCTAssertEqual(bankAfterFunding, 8_000_000, "funding moved money as a transfer")

        // Contribution and withdrawal through the sheet view models.
        let contribute = InvestmentMoveViewModel(investment: mmf, direction: .contribute)
        contribute.accountId = bank.id
        contribute.amountText = "10,000"
        let c = try await contribute.submit(api: api)
        XCTAssertEqual(c?.type, .transfer)
        let valuation = ValuationFormViewModel(investment: try await api.investment(mmf.id))
        valuation.valueText = "30,450"
        let v = try await valuation.submit(api: api)
        XCTAssertEqual(v?.change, 45_000)
        let withdraw = InvestmentMoveViewModel(investment: try await api.investment(mmf.id), direction: .withdraw)
        withdraw.accountId = bank.id
        withdraw.amountText = "5,000"
        _ = try await withdraw.submit(api: api)
        let tooMuch = InvestmentMoveViewModel(investment: try await api.investment(mmf.id), direction: .withdraw)
        tooMuch.accountId = bank.id
        tooMuch.amountText = "1,000,000"
        let rejected = try await tooMuch.submit(api: api)
        XCTAssertNil(rejected)

        let current = try await api.investment(mmf.id)
        XCTAssertEqual(current.currentValue, 2_545_000)
        XCTAssertEqual(current.contributions, 3_000_000)
        XCTAssertEqual(current.withdrawals, 500_000)
        XCTAssertEqual(current.gainLoss, 45_000)
        XCTAssertEqual(current.currentValue, current.netContributions + current.gainLoss)

        // Net worth counts each shilling once; spending money excludes investments.
        let overview = try await api.investments()
        XCTAssertEqual(overview.investments.count, 6)
        let d = try await api.dashboard(month: nil)
        XCTAssertEqual(d.liquidBalance, 7_500_000)
        XCTAssertEqual(d.availableToSpend, d.liquidBalance)
        XCTAssertEqual(d.investmentValue, overview.totalValue)
        XCTAssertEqual(d.totalAssets, d.liquidBalance + d.investmentValue)
        XCTAssertEqual(d.netWorth, d.totalAssets - d.totalLiabilities)
        XCTAssertEqual(d.monthlyIncome, 0, "valuations and withdrawals are not income")
        XCTAssertEqual(d.monthlyExpenses, 0, "contributions are not expenses")

        // Reverse the valuation: value returns, history keeps it marked reversed.
        let vtx = try XCTUnwrap(v?.transactionId)
        let vt = try await api.transaction(vtx).transaction
        XCTAssertEqual(vt.type, .valuation)
        _ = try await api.reverseTransaction(vtx, ReverseTransactionRequest(version: vt.version), idempotencyKey: key())
        let afterReversal = try await api.investment(mmf.id)
        XCTAssertEqual(afterReversal.currentValue, 2_500_000)
        XCTAssertEqual(afterReversal.gainLoss, 0)
        let history = try await api.valuations(mmf.id)
        XCTAssertEqual(history.first?.status, .reversed)

        // Activity labels.
        let data = AppData(api: api)
        await data.load()
        XCTAssertNil(data.loadError)
        XCTAssertEqual(data.investments.count, 6)
        XCTAssertFalse(data.accounts.contains { $0.id == mmf.id }, "investments aren't everyday accounts")
        let activity = try await api.transactions(filter: TransactionFilter(accountId: mmf.id)).transactions
        XCTAssertTrue(activity.contains { data.transferKind($0) == .contribution })
        XCTAssertTrue(activity.contains { data.transferKind($0) == .withdrawal })
        XCTAssertTrue(activity.allSatisfy { data.involvesInvestment($0) })
    }

    /// Recurring expenses end to end: registering posts nothing; paying
    /// posts one expense; a second tap is refused; pause skips later months.
    @MainActor
    func testRecurringExpensesLiveFlow() async throws {
        _ = try await register()
        var acctReq = CreateAccountRequest(name: "M-Pesa", kind: .mpesa)
        acctReq.openingBalance = 1_000_000
        let mpesa = try await api.createAccount(acctReq, idempotencyKey: key())
        let expenseCategories = try await api.categories(kind: .expense)
        let subs = try XCTUnwrap(expenseCategories.first { $0.name == "Subscriptions" })

        let form = RecurringFormViewModel(expense: nil)
        form.defaultAccountId = mpesa.id
        form.name = "Netflix"
        form.amountText = "1,100"
        form.categoryId = subs.id
        form.dueDay = 31
        form.chooseFirstMonth(YearMonth(LocalDate.today()).adding(months: -1))
        let created = await form.submit(api: api)
        XCTAssertTrue(created, "\(form.fieldErrors) \(form.errorMessage ?? "")")

        let balanceAfterCreate = try await balance(mpesa.id)
        XCTAssertEqual(balanceAfterCreate, 1_000_000, "registering a bill posts nothing")
        let lastMonth = try await api.recurringMonth(YearMonth(LocalDate.today()).adding(months: -1))
        let overdue = try XCTUnwrap(lastMonth.payments.first)
        XCTAssertEqual(overdue.status, .overdue)
        let thisMonth = try await api.recurringMonth(nil)
        XCTAssertEqual(thisMonth.payments.first?.status, .pending)

        let pay = PayRecurringViewModel(payment: overdue)
        pay.accountId = mpesa.id
        pay.amountText = "1,200"
        let paid = await pay.submit(api: api)
        XCTAssertEqual(paid?.status, .paid)
        XCTAssertEqual(paid?.paidAmount, 120_000)
        let afterPay = try await balance(mpesa.id)
        XCTAssertEqual(afterPay, 880_000)

        // A second tap (new request) is refused; the balance doesn't move.
        let again = PayRecurringViewModel(payment: overdue)
        again.accountId = mpesa.id
        let second = await again.submit(api: api)
        XCTAssertNil(second)
        XCTAssertNotNil(again.errorMessage)
        let afterSecond = try await balance(mpesa.id)
        XCTAssertEqual(afterSecond, 880_000)
        let d = try await api.dashboard(month: nil)
        XCTAssertEqual(d.availableToSpend, 880_000, "unpaid bills don't reduce available to spend")

        // Pause, then resume.
        let list = try await api.recurringExpenses()
        let expense = try XCTUnwrap(list.first)
        let paused = try await api.pauseRecurringExpense(expense.id, version: expense.version)
        XCTAssertEqual(paused.expense.status, .paused)
        let next = try await api.recurringMonth(YearMonth(LocalDate.today()).adding(months: 1))
        XCTAssertEqual(next.payments.first?.status, .skipped)
        XCTAssertEqual(next.totals.expected, 0)
        let resumed = try await api.resumeRecurringExpense(expense.id, version: paused.expense.version)
        XCTAssertEqual(resumed.expense.status, .active)
        XCTAssertTrue(resumed.payments.contains { $0.status == .paid && $0.paidAmount == 120_000 }, "history kept")
    }

    /// Removing keeps paid history; reminders follow the server's upcoming list.
    @MainActor
    func testRecurringRemovalAndReminders() async throws {
        _ = try await register()
        var acctReq = CreateAccountRequest(name: "Bank", kind: .bank)
        acctReq.openingBalance = 1_000_000
        let bank = try await api.createAccount(acctReq, idempotencyKey: key())
        let categories = try await api.categories(kind: .expense)
        let cat = try XCTUnwrap(categories.first)
        let thisMonth = YearMonth(LocalDate.today())
        var req = CreateRecurringExpenseRequest(name: "Internet", amount: 300_000, categoryId: cat.id, dueDay: 31,
                                                firstMonth: thisMonth.adding(months: -1).description)
        req.remindersEnabled = true
        let created = try await api.createRecurringExpense(req, idempotencyKey: key())
        XCTAssertTrue(created.expense.remindersEnabled)

        // Reminders for this month's (pending) payment.
        let upcoming = try await api.upcomingRecurringPayments()
        let current = try XCTUnwrap(upcoming.payments.first { $0.month == thisMonth.description })
        let center = LiveFakeCenter()
        let scheduler = ReminderScheduler(center: center)
        await scheduler.reconcile(api: api)
        let expected = ReminderPlanner.plan(payments: upcoming.payments, now: Date(), calendar: .current).map(\.identifier)
        XCTAssertEqual(Set(center.requests.keys), Set(expected))

        // Pay last month (history), then remove: reminders stop, history stays.
        let last = try await api.recurringMonth(thisMonth.adding(months: -1))
        let lastPayment = try XCTUnwrap(last.payments.first)
        let paid = try await api.payRecurringPayment(lastPayment.id, PayRecurringPaymentRequest(accountId: bank.id),
                                                     idempotencyKey: key())
        XCTAssertEqual(paid.status, .paid)
        let removed = try await api.removeRecurringExpense(created.expense.id, version: created.expense.version)
        XCTAssertEqual(removed.expense.status, .removed)
        XCTAssertTrue(removed.payments.contains { $0.id == lastPayment.id && $0.status == .paid })
        XCTAssertTrue(removed.payments.contains { $0.id == current.id && $0.status == .cancelled })
        await scheduler.reconcile(api: api)
        XCTAssertTrue(center.requests.isEmpty, "a removed expense has no reminders")
        let remaining = try await api.recurringExpenses()
        XCTAssertTrue(remaining.isEmpty)
        let balanceAfter = try await balance(bank.id)
        XCTAssertEqual(balanceAfter, 700_000, "the paid month stays recorded; removal changes nothing")
    }

    /// The Add Expense screen (Home → Expense): one-off records an expense now;
    /// recurring creates a schedule with chosen reminders and posts nothing.
    @MainActor
    func testAddExpenseOneOffAndRecurring() async throws {
        _ = try await register()
        var acctReq = CreateAccountRequest(name: "M-Pesa", kind: .mpesa)
        acctReq.openingBalance = 1_000_000
        let mpesa = try await api.createAccount(acctReq, idempotencyKey: key())
        let categories = try await api.categories(kind: .expense)
        let subs = try XCTUnwrap(categories.first { $0.name == "Subscriptions" })

        // One-off: an actual expense.
        let oneOff = TransactionFormViewModel(mode: .create(.expense))
        oneOff.descriptionText = "Lunch"
        oneOff.amountText = "450"
        oneOff.accountId = mpesa.id
        oneOff.categoryId = categories.first?.id
        let t = await oneOff.submit(api: api)
        XCTAssertEqual(t?.type, .expense)
        XCTAssertEqual(t?.description, "Lunch")
        let afterOneOff = try await balance(mpesa.id)
        XCTAssertEqual(afterOneOff, 955_000)

        // Recurring: a schedule only; reminders 7 days before.
        let rec = TransactionFormViewModel(mode: .create(.expense))
        rec.expenseKind = .recurring
        rec.accountId = mpesa.id
        rec.descriptionText = "Netflix"
        rec.amountText = "1,100"
        rec.categoryId = subs.id
        rec.recurring.dueDay = 4
        rec.recurring.remind3 = false
        let ok = await rec.submitRecurring(api: api)
        XCTAssertTrue(ok, "\(rec.recurring.fieldErrors) \(rec.errorMessage ?? "")")
        let afterRecurring = try await balance(mpesa.id)
        XCTAssertEqual(afterRecurring, 955_000, "no money taken for a recurring schedule")
        let expenses = try await api.transactions(filter: TransactionFilter(type: .expense)).transactions
        XCTAssertEqual(expenses.count, 1, "only the one-off expense is recorded")
        let list = try await api.recurringExpenses()
        let netflix = try XCTUnwrap(list.first { $0.name == "Netflix" })
        XCTAssertEqual(netflix.amount, 110_000)
        XCTAssertEqual(netflix.dueDay, 4)
        XCTAssertEqual(netflix.reminderDays, [7], "reminder preferences saved")

        // Monthly payments still work: pay the next one from M-Pesa.
        let next = try XCTUnwrap(netflix.nextPayment)
        let paid = try await api.payRecurringPayment(next.id, PayRecurringPaymentRequest(accountId: mpesa.id),
                                                     idempotencyKey: key())
        XCTAssertEqual(paid.status, .paid)
        let afterPaying = try await balance(mpesa.id)
        XCTAssertEqual(afterPaying, 845_000)
    }

    /// "Paid from": an expense or bill payment is taken from exactly the
    /// account chosen (M-Pesa, bank or cash), through the same view models
    /// the screens use; creating a schedule takes nothing from any account.
    @MainActor
    func testPaidFromPostsAgainstTheChosenAccount() async throws {
        _ = try await register()
        func open(_ name: String, _ kind: AccountKind, _ balance: Int64) async throws -> Account {
            var r = CreateAccountRequest(name: name, kind: kind)
            r.openingBalance = balance
            return try await api.createAccount(r, idempotencyKey: key())
        }
        let mpesa = try await open("M-Pesa", .mpesa, 1_000_000)
        let bank = try await open("Equity Bank", .bank, 5_000_000)
        let cash = try await open("Wallet", .cash, 1_000_000)
        let all = [mpesa, bank, cash]
        func balances() async throws -> [Int64] {
            var out: [Int64] = []
            for a in all { out.append(try await balance(a.id)) }
            return out
        }
        let categories = try await api.categories(kind: .expense)
        let food = try XCTUnwrap(categories.first)
        let subs = try XCTUnwrap(categories.first { $0.name == "Subscriptions" })

        // With several accounts nothing is preselected for an expense.
        XCTAssertNil(TransactionFormViewModel.defaultPaidFrom(all))

        // One-off expenses: each comes out of the chosen account only.
        var expected = try await balances()
        XCTAssertEqual(expected, [1_000_000, 5_000_000, 1_000_000])
        for (index, account) in all.enumerated() {
            let form = TransactionFormViewModel(mode: .create(.expense))
            form.descriptionText = "Paid from \(account.name)"
            form.amountText = "100"
            form.categoryId = food.id
            form.accountId = account.id
            let t = await form.submit(api: api)
            XCTAssertEqual(t?.accountId, account.id, "\(form.fieldErrors) \(form.errorMessage ?? "")")
            expected[index] -= 10_000
            let now = try await balances()
            XCTAssertEqual(now, expected, "only \(account.name) is reduced")
        }

        // A recurring schedule with the bank as its Paid from account: the
        // choice is saved as the default; nothing is taken anywhere.
        let rec = TransactionFormViewModel(mode: .create(.expense))
        rec.expenseKind = .recurring
        rec.descriptionText = "Internet"
        rec.amountText = "3,000"
        rec.categoryId = subs.id
        rec.recurring.dueDay = 15
        XCTAssertFalse(rec.canSubmit, "Paid from is required for a schedule too")
        rec.accountId = bank.id
        let created = await rec.submitRecurring(api: api)
        XCTAssertTrue(created, "\(rec.recurring.fieldErrors) \(rec.errorMessage ?? "")")
        let afterSchedule = try await balances()
        XCTAssertEqual(afterSchedule, expected, "creating a schedule deducts nothing")
        let expensesAfterSchedule = try await api.transactions(filter: TransactionFilter(type: .expense)).transactions
        XCTAssertEqual(expensesAfterSchedule.count, 3, "no expense transaction for the schedule")
        let recurringList = try await api.recurringExpenses()
        let internet = try XCTUnwrap(recurringList.first { $0.name == "Internet" })
        XCTAssertEqual(internet.defaultAccountId, bank.id, "the chosen account is saved")

        // Unpaid months carry the default. The first record may fall this
        // month or next (first-period rule, D35).
        let current = YearMonth(LocalDate.today())
        var months: [RecurringPayment] = []
        for offset in 0...2 { months += try await api.recurringMonth(current.adding(months: offset)).payments }
        let unpaid = months.filter { $0.recurringExpenseId == internet.id && $0.status.isUnpaid }
            .sorted { $0.dueDate < $1.dueDate }
        XCTAssertGreaterThanOrEqual(unpaid.count, 2)
        XCTAssertTrue(unpaid.allSatisfy { $0.defaultAccountId == bank.id })

        // Without any account the payment is refused and nothing moves.
        let noAccount = PayRecurringViewModel(payment: unpaid[0])
        let refused = await noAccount.submit(api: api)
        XCTAssertNil(refused)
        XCTAssertEqual(noAccount.fieldErrors["account_id"], "Choose the account you paid from.")
        let unchanged = try await balances()
        XCTAssertEqual(unchanged, expected)

        // Mark as paid preselects the bank; confirming takes it from the bank only.
        let pay = PayRecurringViewModel(payment: unpaid[0])
        pay.applyDefaultAccount(all)
        XCTAssertEqual(pay.accountId, bank.id, "the saved default is preselected")
        let paid = await pay.submit(api: api)
        XCTAssertEqual(paid?.status, .paid)
        XCTAssertEqual(paid?.accountId, bank.id)
        expected[1] -= 300_000
        let afterPay = try await balances()
        XCTAssertEqual(afterPay, expected, "the bill is taken from the bank only")

        // Next month: paid from cash instead, for that payment only.
        let payCash = PayRecurringViewModel(payment: unpaid[1])
        payCash.applyDefaultAccount(all)
        XCTAssertEqual(payCash.accountId, bank.id)
        payCash.accountId = cash.id
        let paidCash = await payCash.submit(api: api)
        XCTAssertEqual(paidCash?.accountId, cash.id)
        expected[2] -= 300_000
        let afterCash = try await balances()
        XCTAssertEqual(afterCash, expected, "only cash is reduced")
        let stillBank = try await api.recurringExpenses().first { $0.id == internet.id }
        XCTAssertEqual(stillBank?.defaultAccountId, bank.id, "the default doesn't change")

        // Ledger: each payment is one posted expense from the account used.
        let paymentsTx = try await api.transactions(filter: TransactionFilter(type: .expense)).transactions
            .filter { $0.categoryId == subs.id && $0.amount == 300_000 }
        XCTAssertEqual(paymentsTx.count, 2)
        XCTAssertEqual(Set(paymentsTx.compactMap(\.accountId)), [bank.id, cash.id])
        XCTAssertTrue(paymentsTx.allSatisfy { $0.amount == 300_000 && $0.status == .posted })
        let dashboard = try await api.dashboard(month: nil)
        XCTAssertEqual(dashboard.availableToSpend, expected.reduce(0, +), "available to spend = sum of balances")
    }

    func testFullMoneyFlow() async throws {
        _ = try await register()

        // Accounts: M-Pesa and bank with opening balances, cash empty.
        var mpesaReq = CreateAccountRequest(name: "M-Pesa", kind: .mpesa)
        mpesaReq.institution = "Safaricom"
        mpesaReq.openingBalance = 1_000_000 // KES 10,000.00
        let mpesa = try await api.createAccount(mpesaReq, idempotencyKey: key())
        var bankReq = CreateAccountRequest(name: "Equity", kind: .bank)
        bankReq.openingBalance = 5_000_000 // KES 50,000.00
        let bank = try await api.createAccount(bankReq, idempotencyKey: key())
        let cash = try await api.createAccount(CreateAccountRequest(name: "Wallet", kind: .cash), idempotencyKey: key())
        XCTAssertEqual(mpesa.balance, 1_000_000)
        XCTAssertEqual(bank.balance, 5_000_000)
        XCTAssertEqual(cash.balance, 0)
        let kinds = Set(try await api.accounts().map(\.kind))
        XCTAssertEqual(kinds, [.mpesa, .bank, .cash])

        // Default categories exist after registration.
        let incomeCategories = try await api.categories(kind: .income)
        let incomeCategory = try XCTUnwrap(incomeCategories.first)
        let expenseCategories = try await api.categories(kind: .expense)
        let expenseCategory = try XCTUnwrap(expenseCategories.first)

        // Opening balances are not income.
        let before = try await api.dashboard(month: nil)
        XCTAssertEqual(before.monthlyIncome, 0)
        XCTAssertEqual(before.monthlyExpenses, 0)
        XCTAssertEqual(before.totalBalance, 6_000_000)

        // Income KES 20,000 into the bank — retried with the same key.
        let incomeReq = CreateTransactionRequest(type: .income, amount: 2_000_000,
                                                 accountId: bank.id, categoryId: incomeCategory.id,
                                                 description: "Salary")
        let incomeKey = key()
        let income = try await api.createTransaction(incomeReq, idempotencyKey: incomeKey)
        let replay = try await api.createTransaction(incomeReq, idempotencyKey: incomeKey)
        XCTAssertEqual(replay.id, income.id, "idempotent retry returns the original transaction")

        // Expense KES 1,500 from M-Pesa.
        let expense = try await api.createTransaction(
            CreateTransactionRequest(type: .expense, amount: 150_000, accountId: mpesa.id,
                                     categoryId: expenseCategory.id, description: "Lunch"),
            idempotencyKey: key())

        // Transfer KES 5,000 bank → M-Pesa with a KES 30 fee.
        var transferReq = CreateTransactionRequest(type: .transfer, amount: 500_000)
        transferReq.fromAccountId = bank.id
        transferReq.toAccountId = mpesa.id
        transferReq.feeAmount = 3_000
        let transfer = try await api.createTransaction(transferReq, idempotencyKey: key())
        XCTAssertEqual(transfer.type, .transfer)
        XCTAssertEqual(transfer.lines.reduce(Int64(0)) { $0 + ($1.accountId != nil ? $1.amount : 0) }, -3_000,
                       "account legs net to minus the fee")

        let mpesaBalance = try await balance(mpesa.id)
        let bankBalance = try await balance(bank.id)
        XCTAssertEqual(mpesaBalance, 1_000_000 - 150_000 + 500_000)
        XCTAssertEqual(bankBalance, 5_000_000 + 2_000_000 - 500_000 - 3_000)
        let cashBalance = try await balance(cash.id)
        XCTAssertEqual(cashBalance, 0)

        // Dashboard: the transfer principal is neither income nor expense; the fee is an expense.
        let dash = try await api.dashboard(month: nil)
        XCTAssertEqual(dash.monthlyIncome, 2_000_000)
        XCTAssertEqual(dash.monthlyExpenses, 150_000 + 3_000)
        XCTAssertEqual(dash.netCashFlow, 2_000_000 - 153_000)
        XCTAssertEqual(dash.totalBalance, mpesaBalance + bankBalance)
        XCTAssertFalse(dash.recentTransactions.isEmpty)
        XCTAssertEqual(dash.spendingByCategory.reduce(0) { $0 + $1.amount }, 153_000)

        // History and filters.
        var filter = TransactionFilter()
        filter.accountId = mpesa.id
        let mpesaHistory = try await api.transactions(filter: filter)
        XCTAssertTrue(mpesaHistory.transactions.contains { $0.id == expense.id })
        XCTAssertTrue(mpesaHistory.transactions.contains { $0.id == transfer.id })
        filter = TransactionFilter()
        filter.query = "lunch"
        let searched = try await api.transactions(filter: filter)
        XCTAssertEqual(searched.transactions.map(\.id), [expense.id])

        // Reverse the expense: balance and dashboard restored, history kept.
        let reversed = try await api.reverseTransaction(expense.id, ReverseTransactionRequest(version: expense.version),
                                                        idempotencyKey: key())
        XCTAssertEqual(reversed.status, .reversed)
        let mpesaAfterReverse = try await balance(mpesa.id)
        XCTAssertEqual(mpesaAfterReverse, 1_000_000 + 500_000)
        let afterReverse = try await api.dashboard(month: nil)
        XCTAssertEqual(afterReverse.monthlyExpenses, 3_000)
        let detail = try await api.transaction(expense.id)
        XCTAssertEqual(detail.journalEntries.map(\.kind), [.standard, .reversal])
        for entry in detail.journalEntries {
            XCTAssertEqual(entry.lines.reduce(0) { $0 + $1.amount }, 0, "every entry balances")
        }
        do {
            _ = try await api.reverseTransaction(expense.id, ReverseTransactionRequest(version: reversed.version),
                                                 idempotencyKey: key())
            XCTFail("second reversal must fail")
        } catch let error as APIError {
            XCTAssertEqual(error.status, 409)
        }

        // Correct the income amount: reversal + repost.
        let incomeNow = try await api.transaction(income.id).transaction
        let corrected = try await api.correctTransaction(
            income.id,
            CorrectTransactionRequest(amount: 2_500_000, transactionDate: incomeNow.transactionDate,
                                      accountId: bank.id, categoryId: incomeCategory.id,
                                      description: "Salary", version: incomeNow.version),
            idempotencyKey: key())
        XCTAssertEqual(corrected.amount, 2_500_000)
        let bankAfterCorrection = try await balance(bank.id)
        XCTAssertEqual(bankAfterCorrection, bankBalance + 500_000)
        let afterCorrection = try await api.dashboard(month: nil)
        XCTAssertEqual(afterCorrection.monthlyIncome, 2_500_000)

        // Archiving a non-empty account is refused.
        do {
            let mpesaNow = try await api.account(mpesa.id)
            _ = try await api.archiveAccount(mpesa.id, version: mpesaNow.version)
            XCTFail("archive of a funded account must fail")
        } catch let error as APIError {
            XCTAssertEqual(error.code, "account_not_empty")
        }
        // An empty account can be archived.
        let archived = try await api.archiveAccount(cash.id, version: cash.version)
        XCTAssertEqual(archived.status, .archived)
    }

    func testCategoriesAndProfile() async throws {
        let auth = try await register()
        let created = try await api.createCategory(CreateCategoryRequest(name: "Side hustle", kind: .income,
                                                                          icon: "briefcase", color: "#1E8E5A"))
        XCTAssertFalse(created.isDefault)
        let renamed = try await api.updateCategory(created.id, UpdateCategoryRequest(
            name: "Consulting", icon: "briefcase", color: nil, version: created.version))
        XCTAssertEqual(renamed.name, "Consulting")
        XCTAssertNil(renamed.color)
        let archived = try await api.archiveCategory(renamed.id, version: renamed.version)
        XCTAssertEqual(archived.status, .archived)
        let activeIncome = try await api.categories(kind: .income)
        XCTAssertFalse(activeIncome.contains { $0.id == created.id })

        let me = try await api.updateMe(UpdateMeRequest(displayName: "Renamed", version: auth.user.version))
        XCTAssertEqual(me.displayName, "Renamed")
        // Stale version is a conflict, never a silent overwrite.
        do {
            _ = try await api.updateMe(UpdateMeRequest(displayName: "Again", version: auth.user.version))
            XCTFail("stale version must conflict")
        } catch let error as APIError {
            XCTAssertEqual(error.code, "version_conflict")
        }

        let sessions = try await api.sessions()
        XCTAssertEqual(sessions.filter(\.current).count, 1)
    }

    func testRefreshRotationAndLogout() async throws {
        let auth = try await register()
        // Rotate: the old refresh token is spent afterwards.
        let rotated = try await api.client.send(
            Endpoint(method: "POST", path: "/api/v1/auth/refresh",
                     body: try client.encode(RefreshRequest(refreshToken: auth.refreshToken)), requiresAuth: false),
            as: AuthResponse.self)
        XCTAssertNotEqual(rotated.refreshToken, auth.refreshToken)
        await client.storeTokens(from: rotated)
        _ = try await api.me()

        try await api.logout()
        do {
            _ = try await api.me()
            XCTFail("revoked session must be rejected")
        } catch {
            XCTAssertEqual(error as? APIError, .unauthenticated)
        }
    }

    func testWrongPasswordIsRejected() async throws {
        let auth = try await register()
        do {
            _ = try await api.login(LoginRequest(email: auth.user.email!, password: "wrong password!"))
            XCTFail("expected invalid credentials")
        } catch let error as APIError {
            XCTAssertEqual(error.code, "invalid_credentials")
        }
    }
}

/// Records scheduled reminders without touching the simulator's notification centre.
final class LiveFakeCenter: NotificationCenterClient, @unchecked Sendable {
    var requests: [String: UNNotificationRequest] = [:]
    func authorizationStatus() async -> UNAuthorizationStatus { .authorized }
    func requestAuthorization() async throws -> Bool { true }
    func pendingRequests() async -> [UNNotificationRequest] { Array(requests.values) }
    func add(_ request: UNNotificationRequest) async throws { requests[request.identifier] = request }
    func removePending(identifiers: [String]) { identifiers.forEach { requests[$0] = nil } }
    func deliveredNotifications() async -> [InboxNotification] { [] }
}
