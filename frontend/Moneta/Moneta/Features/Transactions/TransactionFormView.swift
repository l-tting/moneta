import SwiftUI

@MainActor
@Observable
final class TransactionFormViewModel {
    enum Mode: Equatable {
        case create(NewTransactionType)
        case correct(Transaction)
    }

    let mode: Mode
    let type: TransactionType
    var amountText = ""
    var accountId: UUID?
    var categoryId: UUID?
    var fromAccountId: UUID?
    var toAccountId: UUID?
    var feeText = ""
    var feeCategoryId: UUID?
    var date = Date()
    var descriptionText = ""
    var payee = ""
    var notes = ""

    var isSubmitting = false
    var errorMessage: String?
    var fieldErrors: [String: String] = [:]

    /// Expenses can be one-off (recorded now) or recurring (a monthly
    /// schedule; nothing is recorded until a month is marked paid).
    enum ExpenseKind: Hashable { case oneOff, recurring }
    var expenseKind: ExpenseKind = .oneOff
    /// Recurring mode reuses the recurring-expense logic and API (D34–D40).
    let recurring = RecurringFormViewModel(expense: nil)
    var offersRecurring: Bool { mode == .create(.expense) }
    var isRecurring: Bool { offersRecurring && expenseKind == .recurring }

    private var createKeys = IdempotencyKeys<CreateTransactionRequest>()
    private var correctKeys = IdempotencyKeys<CorrectTransactionRequest>()

    init(mode: Mode) {
        self.mode = mode
        switch mode {
        case let .create(t):
            type = TransactionType(rawValue: t.rawValue)!
        case let .correct(t):
            type = t.type
            amountText = MoneyFormatter.editableText(t.amount, currency: t.currency)
            accountId = t.accountId
            categoryId = t.categoryId
            fromAccountId = t.fromAccountId
            toAccountId = t.toAccountId
            if let fee = t.feeAmount, fee > 0 { feeText = MoneyFormatter.editableText(fee, currency: t.currency) }
            feeCategoryId = t.feeCategoryId
            date = t.transactionDate.date()
            descriptionText = t.description
            payee = t.payee ?? ""
            notes = t.notes ?? ""
        }
    }

    var title: String {
        switch mode {
        case .create(.income): return "Add income"
        case .create(.expense): return "Add expense"
        case .create(.transfer): return "Transfer money"
        case .correct: return "Correct transaction"
        }
    }

    var categoryKind: CategoryKind? {
        switch type {
        case .income: return .income
        case .expense: return .expense
        default: return nil
        }
    }

    var isCorrection: Bool { if case .correct = mode { return true } else { return false } }

    /// Pre-selects the first active account/category so the common case is
    /// one tap. An expense's "Paid from" account is the exception: it is
    /// preselected only when there is a single account, so with several the
    /// user always chooses which one actually paid.
    func applyDefaults(_ data: AppData) {
        guard !isCorrection else { return }
        let accounts = data.activeAccounts
        if type == .transfer {
            if fromAccountId == nil { fromAccountId = accounts.first?.id }
            if toAccountId == nil { toAccountId = accounts.dropFirst().first?.id }
        } else {
            if accountId == nil {
                accountId = type == .expense ? Self.defaultPaidFrom(accounts) : accounts.first?.id
            }
            if categoryId == nil, let kind = categoryKind { categoryId = data.activeCategories(kind).first?.id }
        }
    }

    /// The account an expense or bill payment starts with: the only active
    /// account, or none (the user must choose).
    static func defaultPaidFrom(_ accounts: [Account]) -> UUID? {
        accounts.count == 1 ? accounts.first?.id : nil
    }

    private func trimmed(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// Validates input; returns the parsed (amount, fee) when valid.
    func validate(today: LocalDate = .today()) -> (amount: Int64, fee: Int64?)? {
        fieldErrors = [:]
        var amount: Int64 = 0
        do {
            amount = try MoneyFormatter.parse(amountText)
            if amount <= 0 { fieldErrors["amount"] = "Enter an amount greater than zero." }
        } catch {
            fieldErrors["amount"] = Self.message(for: error)
        }
        var fee: Int64?
        if type == .transfer, trimmed(feeText) != nil {
            do { fee = try MoneyFormatter.parse(feeText) } catch { fieldErrors["fee_amount"] = Self.message(for: error) }
        }
        switch type {
        case .income, .expense:
            if accountId == nil {
                fieldErrors["account_id"] = type == .expense ? "Choose the account you paid from." : "Choose an account."
            }
            if categoryId == nil { fieldErrors["category_id"] = "Choose a category." }
        case .transfer:
            if fromAccountId == nil { fieldErrors["from_account_id"] = "Choose the account to send from." }
            if toAccountId == nil { fieldErrors["to_account_id"] = "Choose the account to send to." }
            if fromAccountId != nil && fromAccountId == toAccountId {
                fieldErrors["to_account_id"] = "Choose two different accounts."
            }
        case .openingBalance, .valuation:
            break
        }
        if today < LocalDate(date: date) { fieldErrors["transaction_date"] = "The date can't be in the future." }
        if descriptionText.count > 500 { fieldErrors["description"] = "Use at most 500 characters." }
        if payee.count > 200 { fieldErrors["payee"] = "Use at most 200 characters." }
        if notes.count > 5000 { fieldErrors["notes"] = "Use at most 5000 characters." }
        return fieldErrors.isEmpty ? (amount, fee) : nil
    }

    static func message(for error: Error) -> String {
        switch error as? MoneyParseError {
        case .empty: return "Enter an amount."
        case .tooManyDecimals: return "Use at most 2 decimal places."
        case .negative: return "Enter a positive amount."
        case .tooLarge: return "That amount is too large."
        default: return "Enter a valid amount, e.g. 1,500.50."
        }
    }

    func makeCreateRequest(amount: Int64, fee: Int64?) -> CreateTransactionRequest? {
        guard case let .create(newType) = mode else { return nil }
        var r = CreateTransactionRequest(type: newType, amount: amount)
        r.transactionDate = LocalDate(date: date)
        r.description = trimmed(descriptionText)
        r.payee = trimmed(payee)
        r.notes = trimmed(notes)
        switch newType {
        case .income, .expense:
            r.accountId = accountId
            r.categoryId = categoryId
        case .transfer:
            r.fromAccountId = fromAccountId
            r.toAccountId = toAccountId
            if let fee, fee > 0 {
                r.feeAmount = fee
                r.feeCategoryId = feeCategoryId
            }
        }
        return r
    }

    func makeCorrectRequest(amount: Int64, fee: Int64?) -> CorrectTransactionRequest? {
        guard case let .correct(original) = mode else { return nil }
        var r = CorrectTransactionRequest(amount: amount, transactionDate: LocalDate(date: date), version: original.version)
        r.description = trimmed(descriptionText) ?? ""
        r.payee = trimmed(payee)
        r.notes = trimmed(notes)
        switch type {
        case .income, .expense:
            r.accountId = accountId
            r.categoryId = categoryId
        case .transfer:
            r.fromAccountId = fromAccountId
            r.toAccountId = toAccountId
            r.feeAmount = fee ?? 0
            if let fee, fee > 0 { r.feeCategoryId = feeCategoryId }
        case .openingBalance, .valuation:
            break
        }
        return r
    }

    /// Enables the primary action once the required information is there.
    /// Full validation (with messages) still runs on submit.
    var canSubmit: Bool {
        if isSubmitting || recurring.isSubmitting { return false }
        guard let amount = try? MoneyFormatter.parse(amountText), amount > 0 else { return false }
        if isRecurring {
            return !descriptionText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && categoryId != nil
                && accountId != nil
        }
        switch type {
        case .income, .expense: return accountId != nil && categoryId != nil
        case .transfer: return fromAccountId != nil && toAccountId != nil && fromAccountId != toAccountId
        case .openingBalance, .valuation: return true
        }
    }

    /// What's still missing, for the hint under a disabled button.
    var missingHint: String? {
        if (try? MoneyFormatter.parse(amountText)).map({ $0 <= 0 }) ?? true { return "Enter an amount." }
        if isRecurring {
            if descriptionText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Give it a name." }
            if categoryId == nil { return "Choose a category." }
            if accountId == nil { return RecurringFormViewModel.accountMessage }
            return nil
        }
        switch type {
        case .income, .expense:
            if accountId == nil { return type == .expense ? "Choose the account you paid from." : "Choose an account." }
            if categoryId == nil { return "Choose a category." }
        case .transfer:
            if fromAccountId == nil || toAccountId == nil { return "Choose both accounts." }
            if fromAccountId == toAccountId { return "Choose two different accounts." }
        default: break
        }
        return nil
    }

    /// Swaps a transfer's source and destination.
    func swapAccounts() { (fromAccountId, toAccountId) = (toAccountId, fromAccountId) }

    /// Creates the recurring schedule from the shared name/amount/category.
    /// No transaction is posted and no balance changes.
    func syncRecurring() {
        recurring.name = descriptionText
        recurring.amountText = amountText
        recurring.categoryId = categoryId
        recurring.defaultAccountId = accountId
    }

    func submitRecurring(api: MonetaAPI) async -> Bool {
        syncRecurring()
        let ok = await recurring.submit(api: api)
        errorMessage = recurring.errorMessage
        return ok
    }

    func submit(api: MonetaAPI) async -> Transaction? {
        guard !isSubmitting, let parsed = validate() else { return nil }
        let amount = parsed.amount, fee = parsed.fee
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }
        do {
            let result: Transaction
            if let request = makeCreateRequest(amount: amount, fee: fee) {
                result = try await api.createTransaction(request, idempotencyKey: createKeys.key(for: request))
            } else if case let .correct(original) = mode, let request = makeCorrectRequest(amount: amount, fee: fee) {
                result = try await api.correctTransaction(original.id, request, idempotencyKey: correctKeys.key(for: request))
            } else {
                return nil
            }
            Haptics.success()
            return result
        } catch {
            if case let .server(_, _, _, _, details)? = error as? APIError {
                for d in details { fieldErrors[d.field] = d.message }
            }
            errorMessage = error.userMessage
            Haptics.error()
            return nil
        }
    }
}

/// Add Income, Add Expense (one-off or recurring), Transfer, and
/// corrections: one shared layout. The amount leads; the rest is a compact
/// grouped form; the primary action stays pinned above the keyboard.
struct TransactionFormView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppData.self) private var data
    @Environment(SessionStore.self) private var session
    @State private var model: TransactionFormViewModel
    /// Recurring mode shows the Recurring Expenses list; this is true while
    /// the recurring fields (creating one) are shown instead.
    @State private var creatingRecurring: Bool
    /// Opened straight at the recurring fields (from Activity → Recurring):
    /// saving closes the screen rather than returning to the list.
    private let opensAtRecurringFields: Bool
    var onSaved: ((Transaction) -> Void)?
    /// How the form is shown:
    /// - `.pushed`: full screen on the current tab's navigation stack (new
    ///   income, expense and transfer from Home, Cashflow and Recurring
    ///   Expenses). Native back arrow, tab bar hidden, no drag-to-dismiss.
    /// - `.sheet`: its own stack in a sheet (corrections from a transaction's
    ///   detail screen).
    enum Presentation { case sheet, pushed }
    private let presentation: Presentation
    /// Briefly true after a successful save, before the screen closes.
    @State private var saved = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// `startRecurring` opens directly at the recurring expense fields.
    init(mode: TransactionFormViewModel.Mode, presentation: Presentation = .sheet,
         onSaved: ((Transaction) -> Void)? = nil, startRecurring: Bool = false) {
        self.presentation = presentation
        let model = TransactionFormViewModel(mode: mode)
        let direct = startRecurring && model.offersRecurring
        if direct { model.expenseKind = .recurring }
        _model = State(initialValue: model)
        _creatingRecurring = State(initialValue: direct)
        opensAtRecurringFields = direct
        self.onSaved = onSaved
    }

    /// Recurring selected and not adding one: the list replaces the form.
    private var showsRecurringList: Bool { model.isRecurring && !creatingRecurring }

    private var isPushed: Bool { presentation == .pushed }
    private var isBusy: Bool { model.isSubmitting || model.recurring.isSubmitting || saved }

    var body: some View {
        if isPushed {
            form
                .toolbar(.hidden, for: .tabBar)
                // The native back arrow, except while saving, and while adding a
                // recurring expense from the list (back goes to the list first).
                .navigationBarBackButtonHidden(isBusy || (creatingRecurring && !opensAtRecurringFields))
        } else {
            NavigationStack { form }
        }
    }

    private var form: some View {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    if model.offersRecurring && !creatingRecurring { kindSelector }
                    if showsRecurringList {
                        RecurringExpensesList {
                            hideKeyboard()
                            withAnimation(.snappy(duration: 0.25)) { creatingRecurring = true }
                        }
                    } else {
                        entryForm
                    }

                    if let message = model.errorMessage, !showsRecurringList { ErrorBanner(message: message) }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 24)
                .animation(.snappy(duration: 0.25), value: model.expenseKind)
                .animation(.snappy(duration: 0.25), value: creatingRecurring)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Theme.background)
            .safeAreaInset(edge: .bottom) {
                if !showsRecurringList {
                    SubmitBar(title: saveTitle, isSubmitting: model.isSubmitting || model.recurring.isSubmitting,
                              isEnabled: model.canSubmit, hint: model.missingHint, succeeded: saved) {
                        Task { await save() }
                    }
                }
            }
            .navigationTitle(navigationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: PaidTransactionRoute.self) { TransactionDetailView(transactionID: $0.id) }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if creatingRecurring && !opensAtRecurringFields {
                        Button {
                            hideKeyboard()
                            withAnimation(.snappy(duration: 0.25)) { creatingRecurring = false }
                        } label: {
                            Label("Recurring Expenses", systemImage: "chevron.left").labelStyle(.titleAndIcon)
                        }
                        .disabled(model.recurring.isSubmitting)
                    } else if !isPushed {
                        Button("Cancel") { dismiss() }.disabled(model.isSubmitting)
                    }
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { hideKeyboard() }
                }
            }
            .interactiveDismissDisabled(isBusy)
            .task {
                if !data.isLoaded { await data.load() }
                model.applyDefaults(data)
            }
    }

    /// Shows "Saved" for a moment (shorter with Reduce Motion), then closes.
    private func finish() async {
        saved = true
        try? await Task.sleep(for: reduceMotion ? .milliseconds(150) : .milliseconds(350))
        dismiss()
    }

    private var navigationTitle: String {
        if showsRecurringList { return "Recurring Expenses" }
        if model.isRecurring { return "New recurring expense" }
        return model.title
    }

    /// The amount and fields for the selected kind of entry.
    @ViewBuilder
    private var entryForm: some View {
                    amountSection

                    switch model.type {
                    case .expense where model.isRecurring:
                        recurringForm
                    case .income, .expense:
                        incomeExpenseForm
                    case .transfer:
                        transferForm
                    case .openingBalance, .valuation:
                        otherForm
                    }
    }

    private var saveTitle: String {
        if model.isRecurring { return "Add recurring expense" }
        switch model.mode {
        case .correct: return "Save correction"
        case .create(.income): return "Add income"
        case .create(.expense): return "Add expense"
        case .create(.transfer): return "Transfer"
        }
    }

    // MARK: Expense kind

    /// One-off or recurring, as two clear choices with a one-line explanation.
    private var kindSelector: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                kindOption(.oneOff, "One-off", "bolt.fill")
                kindOption(.recurring, "Recurring", "arrow.triangle.2.circlepath")
            }
            .padding(4)
            .background(Theme.fill, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
            Text(model.isRecurring
                 ? "Bills that repeat every month. The account you choose is used when you mark a month as paid; nothing is taken until then."
                 : "Recorded now and taken from the account you choose.")
                .font(.caption).foregroundStyle(.secondary)
                .padding(.horizontal, 4)
        }
    }

    private func kindOption(_ kind: TransactionFormViewModel.ExpenseKind, _ title: String, _ symbol: String) -> some View {
        let selected = model.expenseKind == kind
        return Button {
            if kind == .recurring { hideKeyboard() }
            model.expenseKind = kind
        } label: {
            Label(title, systemImage: symbol)
                .font(.subheadline.weight(selected ? .semibold : .medium))
                .foregroundStyle(selected ? Color.primary : Color.secondary)
                .frame(maxWidth: .infinity, minHeight: 36)
                .background {
                    if selected {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Theme.surface)
                            .shadow(color: .black.opacity(0.08), radius: 3, y: 1)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .sensoryFeedback(.selection, trigger: selected)
    }

    // MARK: Amount

    private var amountSection: some View {
        VStack(spacing: 8) {
            MoneyInput(label: "Amount", text: $model.amountText, currency: currency,
                       isInvalid: hasError("amount"),
                       autoFocus: !model.isCorrection && model.amountText.isEmpty)
            if let e = err("amount") { FormError(message: e) }
            if model.isCorrection {
                Text("Changing the amount, date, accounts or category reverses the original entry and posts a corrected one. Nothing is deleted.")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
    }

    // MARK: Income / one-off expense

    private var incomeExpenseForm: some View {
        let income = model.type == .income
        return VStack(alignment: .leading, spacing: 24) {
            FormGroup {
                FormTextRow(label: "Name", placeholder: income ? "e.g. Salary" : "e.g. Lunch",
                            text: $model.descriptionText, error: err("description"), capitalization: .words)
                FormDivider()
                if let kind = model.categoryKind {
                    CategoryPickerRow(categories: data.activeCategories(kind), selection: $model.categoryId,
                                      error: err("category_id"))
                    FormDivider()
                }
                AccountPickerRow(label: income ? "Received in" : "Paid from",
                                 accounts: accountOptions(including: model.accountId),
                                 selection: $model.accountId, error: err("account_id"))
                FormDivider()
                dateRow(income ? "Date received" : "Date spent")
            }
            FormGroup(header: "Optional") {
                FormTextRow(label: income ? "From" : "Paid to", placeholder: income ? "Payer" : "Shop or person",
                            text: $model.payee, error: err("payee"), capitalization: .words)
                FormDivider()
                notesRow
            }
        }
    }

    // MARK: Transfer

    private var transferForm: some View {
        VStack(alignment: .leading, spacing: 24) {
            // Source and destination in one block, linked by a swap button.
            FormGroup {
                AccountPickerRow(label: "From", accounts: accountOptions(including: model.fromAccountId),
                                 selection: $model.fromAccountId, unavailable: model.toAccountId,
                                 unavailableReason: "Receiving the money", error: err("from_account_id"))
                FormDivider()
                AccountPickerRow(label: "To", accounts: accountOptions(including: model.toAccountId),
                                 selection: $model.toAccountId, unavailable: model.fromAccountId,
                                 unavailableReason: "Sending the money", error: err("to_account_id"))
            }
            .overlay {
                Button {
                    withAnimation(.snappy(duration: 0.2)) { model.swapAccounts() }
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.footnote.weight(.bold))
                        .foregroundStyle(Theme.accent)
                        .frame(width: 32, height: 32)
                        .background(Theme.background, in: Circle())
                        .overlay(Circle().strokeBorder(Theme.separator))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Swap accounts")
            }
            FormGroup {
                dateRow("Date")
                FormDivider()
                FormTextRow(label: "Description", placeholder: "Optional", text: $model.descriptionText,
                            error: err("description"))
                FormDivider()
                notesRow
            }
            FormGroup(header: "Fee", footer: "Transfers aren't income or spending. A fee is recorded as an expense paid from the sending account.") {
                FormRow(label: "Transfer fee", error: err("fee_amount")) {
                    MoneyInput(label: "Transfer fee", text: $model.feeText, currency: currency, style: .inline,
                               placeholder: "None", isInvalid: hasError("fee_amount"))
                }
                if !model.feeText.isEmpty {
                    FormDivider()
                    CategoryPickerRow(label: "Fee category", categories: data.activeCategories(.expense),
                                      selection: $model.feeCategoryId, placeholder: "Fees and charges")
                }
            }
        }
    }

    // MARK: Recurring expense

    private var recurringForm: some View {
        @Bindable var recurring = model.recurring
        return VStack(alignment: .leading, spacing: 24) {
            FormGroup {
                FormTextRow(label: "Name", placeholder: "e.g. Netflix, Rent", text: $model.descriptionText,
                            error: err("description"), capitalization: .words)
                FormDivider()
                CategoryPickerRow(categories: data.activeCategories(.expense), selection: $model.categoryId,
                                  error: err("category_id"))
                FormDivider()
                AccountPickerRow(label: "Paid from", accounts: accountOptions(including: model.accountId),
                                 selection: $model.accountId, error: err("account_id"))
                FormDivider()
                FormRow(label: "Due every month on the", error: err("due_day")) {
                    Picker("Due day", selection: $recurring.dueDay) {
                        ForEach(1...31, id: \.self) { Text(RecurringText.ordinal($0)).tag($0) }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }
            }
            FormGroup(header: "Remind me",
                      footer: recurring.dueDay > 28 ? "In shorter months it's due on the last day of the month." : nil) {
                reminderOption(days: 7, isOn: $recurring.remind7)
                FormDivider()
                reminderOption(days: 3, isOn: $recurring.remind3)
            }
        }
    }

    /// One independently selectable reminder, with the date it would next arrive.
    private func reminderOption(days: Int, isOn: Binding<Bool>) -> some View {
        let first = model.recurring.nextReminder(daysBefore: days)
        return Button {
            isOn.wrappedValue.toggle()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: isOn.wrappedValue ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isOn.wrappedValue ? Theme.accent : Theme.textTertiary)
                Text("\(days) days before").foregroundStyle(.primary)
                Spacer()
                if let first {
                    Text("Next on \(first.formatted(.dateTime.day().month(.abbreviated)))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Remind me \(days) days before")
        .accessibilityAddTraits(isOn.wrappedValue ? [.isButton, .isSelected] : .isButton)
        .sensoryFeedback(.selection, trigger: isOn.wrappedValue)
    }

    // MARK: Opening balance / valuation (corrections only)

    private var otherForm: some View {
        FormGroup {
            FormRow(label: "Account") { Text(data.accountName(model.accountId) ?? "—").foregroundStyle(.secondary) }
            FormDivider()
            dateRow("Date")
            FormDivider()
            notesRow
        }
    }

    // MARK: Shared rows

    private func dateRow(_ label: String) -> some View {
        FormRow(label: label, error: err("transaction_date")) {
            DatePicker(label, selection: $model.date, in: ...Date(), displayedComponents: .date)
                .labelsHidden()
        }
    }

    private var notesRow: some View {
        FormRow(label: "Notes", error: err("notes")) {
            TextField("Optional", text: $model.notes, axis: .vertical)
                .lineLimit(1...4)
                .multilineTextAlignment(.trailing)
        }
    }

    // MARK: Saving

    private func save() async {
        if model.isRecurring {
            if await model.submitRecurring(api: data.api) {
                // Ask for notification permission only when reminders were chosen.
                if !model.recurring.reminderDays.isEmpty { await data.reminders.requestPermissionIfNeeded() }
                await data.didChange()
                if opensAtRecurringFields {
                    await finish()
                } else {
                    // Back to the list, which now shows the new expense.
                    model.descriptionText = ""
                    model.amountText = ""
                    withAnimation(.snappy(duration: 0.25)) { creatingRecurring = false }
                }
            }
            return
        }
        if let result = await model.submit(api: data.api) {
            await data.didChange()
            onSaved?(result)
            await finish()
        }
    }

    // MARK: Helpers

    /// The amount's currency: the chosen account's, the corrected
    /// transaction's, else the user's base currency. Never converted.
    private var currency: String {
        if let a = data.account(model.accountId ?? model.fromAccountId) { return a.currency }
        if case let .correct(t) = model.mode { return t.currency }
        return session.baseCurrency
    }

    private func err(_ key: String) -> String? {
        model.isRecurring ? recurringError(key) : model.fieldErrors[key]
    }

    private func hasError(_ key: String) -> Bool { err(key) != nil }

    private func recurringError(_ key: String) -> String? {
        let map: [String: RecurringFormViewModel.Field] = [
            "description": .name, "amount": .amount, "category_id": .category, "due_day": .dueDay,
            "account_id": .account,
        ]
        return map[key].flatMap { model.recurring.fieldErrors[$0] }
    }

    /// Active accounts, plus the currently selected one when correcting a
    /// transaction on an account archived since.
    private func accountOptions(including id: UUID?) -> [Account] {
        var list = data.activeAccounts
        if let id, !list.contains(where: { $0.id == id }), let a = data.account(id) { list.append(a) }
        return list
    }
}

/// Navigation value for a new income, expense or transfer, pushed full
/// screen onto the current tab's stack.
struct ComposeRoute: Hashable {
    let type: NewTransactionType
    /// Expense only: open straight at the recurring fields.
    var startRecurring = false
}

extension View {
    /// Registers the full-screen transaction form for `ComposeRoute` values.
    /// Apply once per navigation stack (at its root).
    func transactionComposerDestination() -> some View {
        navigationDestination(for: ComposeRoute.self) { route in
            TransactionFormView(mode: .create(route.type), presentation: .pushed, startRecurring: route.startRecurring)
        }
    }
}
