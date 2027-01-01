import SwiftUI

@MainActor
@Observable
final class RecurringFormViewModel {
    enum Field: Hashable { case name, amount, category, dueDay, firstMonth, notes, account }

    let existing: RecurringExpense?
    let today: LocalDate
    var name = ""
    var amountText = ""
    var categoryId: UUID?
    var dueDay: Int {
        didSet { if !firstMonthChosen { firstMonth = Self.defaultFirstMonth(today: today, dueDay: dueDay) } }
    }
    /// Create only: the month of the first payment.
    var firstMonth: YearMonth
    private(set) var firstMonthChosen = false
    var notes = ""
    /// The account it is usually paid from (D42): required, saved as the
    /// default and preselected when a month is marked paid. Nothing is
    /// taken from it until then.
    var defaultAccountId: UUID?
    /// Reminders for a new expense (edited on the detail screen afterwards).
    var remind7 = true
    var remind3 = true
    var reminderDays: [Int] { (remind7 ? [7] : []) + (remind3 ? [3] : []) }
    var isSubmitting = false
    var errorMessage: String?
    var fieldErrors: [Field: String] = [:]
    private var keys = IdempotencyKeys<CreateRecurringExpenseRequest>()

    init(expense: RecurringExpense?, today: LocalDate = .today()) {
        existing = expense
        self.today = today
        let day = expense?.dueDay ?? today.day
        dueDay = day
        firstMonth = Self.defaultFirstMonth(today: today, dueDay: day)
        if let e = expense {
            name = e.name
            amountText = MoneyFormatter.editableText(e.amount, currency: e.currency)
            categoryId = e.categoryId
            notes = e.notes ?? ""
            defaultAccountId = e.defaultAccountId
        }
    }

    var isEditing: Bool { existing != nil }

    /// Mirrors the server default: this month if the due day hasn't passed, else next month.
    static func defaultFirstMonth(today: LocalDate, dueDay: Int) -> YearMonth {
        let current = YearMonth(today)
        return today.day > dueDate(in: current, dueDay: dueDay).day ? current.adding(months: 1) : current
    }

    /// The due date in a month: the due day, or the month's last day when shorter.
    static func dueDate(in month: YearMonth, dueDay: Int) -> LocalDate {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let first = cal.date(from: DateComponents(year: month.year, month: month.month, day: 1))!
        let last = cal.range(of: .day, in: .month, for: first)?.count ?? 28
        return LocalDate(year: month.year, month: month.month, day: min(dueDay, last))
    }

    func chooseFirstMonth(_ m: YearMonth) {
        firstMonth = m
        firstMonthChosen = true
    }

    var firstDue: LocalDate { Self.dueDate(in: firstMonth, dueDay: dueDay) }

    /// The first reminder `daysBefore` a due date that is still ahead of
    /// `now` (a reminder for this month's due date may already have passed).
    func nextReminder(daysBefore: Int, now: Date = Date(), calendar: Calendar = .current) -> Date? {
        let today = calendar.startOfDay(for: now)
        var month = firstMonth
        for _ in 0..<3 {
            let due = Self.dueDate(in: month, dueDay: dueDay)
            if let dueDate = calendar.date(from: DateComponents(year: due.year, month: due.month, day: due.day)),
               let reminder = calendar.date(byAdding: .day, value: -daysBefore, to: dueDate), reminder >= today {
                return reminder
            }
            month = month.adding(months: 1)
        }
        return nil
    }
    var canMoveFirstMonthBack: Bool { YearMonth(today).adding(months: -24) < firstMonth }
    var canMoveFirstMonthForward: Bool { firstMonth < YearMonth(today).adding(months: 12) }

    func validate() -> (name: String, amount: Int64, category: UUID)? {
        fieldErrors = [:]
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if n.isEmpty { fieldErrors[.name] = "Give it a name, e.g. Netflix or Rent." }
        else if n.count > 100 { fieldErrors[.name] = "Use at most 100 characters." }
        var amount: Int64 = 0
        do {
            amount = try MoneyFormatter.parse(amountText)
            if amount <= 0 { fieldErrors[.amount] = "Enter an amount greater than zero." }
        } catch {
            fieldErrors[.amount] = TransactionFormViewModel.message(for: error)
        }
        if categoryId == nil { fieldErrors[.category] = "Choose a category." }
        if defaultAccountId == nil { fieldErrors[.account] = Self.accountMessage }
        if !(1...31).contains(dueDay) { fieldErrors[.dueDay] = "Choose a day of the month." }
        if notes.count > 5000 { fieldErrors[.notes] = "Use at most 5000 characters." }
        guard fieldErrors.isEmpty, let categoryId else { return nil }
        return (n, amount, categoryId)
    }

    static let accountMessage = "Choose the account you'll pay it from."

    func makeCreateRequest() -> CreateRecurringExpenseRequest? {
        guard !isEditing, let v = validate() else { return nil }
        let n = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        return CreateRecurringExpenseRequest(name: v.name, amount: v.amount, categoryId: v.category, dueDay: dueDay,
                                             firstMonth: firstMonth.description, notes: n.isEmpty ? nil : n,
                                             reminderDays: reminderDays, defaultAccountId: defaultAccountId)
    }

    func makeUpdateRequest() -> UpdateRecurringExpenseRequest? {
        guard let e = existing, let v = validate() else { return nil }
        let n = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        var r = UpdateRecurringExpenseRequest(name: v.name, amount: v.amount, categoryId: v.category, dueDay: dueDay,
                                              notes: n.isEmpty ? nil : n, version: e.version)
        // Only a change is sent, so an archived default isn't re-validated.
        if defaultAccountId != e.defaultAccountId { r.defaultAccountId = defaultAccountId }
        return r
    }

    func submit(api: MonetaAPI) async -> Bool {
        guard !isSubmitting else { return false }
        errorMessage = nil
        let create = makeCreateRequest()
        let update = create == nil ? makeUpdateRequest() : nil
        guard create != nil || update != nil else { Haptics.error(); return false }
        isSubmitting = true
        defer { isSubmitting = false }
        do {
            if let create {
                _ = try await api.createRecurringExpense(create, idempotencyKey: keys.key(for: create))
            } else if let update, let e = existing {
                _ = try await api.updateRecurringExpense(e.id, update)
            }
            Haptics.success()
            return true
        } catch {
            if case let .server(_, _, _, _, details)? = error as? APIError {
                for d in details {
                    switch d.field {
                    case "name": fieldErrors[.name] = d.message
                    case "amount": fieldErrors[.amount] = d.message
                    case "category_id": fieldErrors[.category] = d.message
                    case "due_day": fieldErrors[.dueDay] = d.message
                    case "first_month": fieldErrors[.firstMonth] = d.message
                    case "notes": fieldErrors[.notes] = d.message
                    case "default_account_id": fieldErrors[.account] = d.message
                    default: break
                    }
                }
            }
            errorMessage = error.userMessage
            Haptics.error()
            return false
        }
    }
}

/// Edits an existing recurring expense. New ones are added from the Add
/// Expense screen (Recurring mode), which uses RecurringFormViewModel too.
struct RecurringFormView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppData.self) private var data
    @State private var model: RecurringFormViewModel
    @FocusState private var focus: RecurringFormViewModel.Field?

    init(expense: RecurringExpense) { _model = State(initialValue: RecurringFormViewModel(expense: expense)) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    field("Name", .name) {
                        TextField("e.g. Netflix, Rent, Internet", text: $model.name)
                            .textInputAutocapitalization(.words)
                            .focused($focus, equals: .name)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Amount").font(.subheadline.weight(.semibold))
                        MoneyInput(label: "Amount", text: $model.amountText,
                                   currency: model.existing?.currency ?? MoneyFormatter.fallbackCurrency,
                                   style: .field, isInvalid: model.fieldErrors[.amount] != nil)
                        fieldError(.amount)
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Category").font(.subheadline.weight(.semibold))
                        CategoryPickerField(categories: data.activeCategories(.expense), selection: $model.categoryId)
                        fieldError(.category)
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Paid from").font(.subheadline.weight(.semibold))
                        AccountChipPicker(accounts: paidFromOptions, selection: $model.defaultAccountId, tint: Theme.expense)
                        fieldError(.account)
                        Text("Preselected when you mark a month as paid. Nothing is taken until then.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    schedule
                    field("Notes (optional)", .notes) {
                        TextField("e.g. Account number, plan", text: $model.notes, axis: .vertical)
                            .lineLimit(1...4).focused($focus, equals: .notes)
                    }

                    if let message = model.errorMessage { ErrorBanner(message: message) }

                    Button {
                        focus = nil
                        Task {
                            if await model.submit(api: data.api) {
                                await data.didChange()
                                dismiss()
                            }
                        }
                    } label: {
                        if model.isSubmitting {
                            HStack(spacing: 10) { ProgressView().tint(.white); Text("Saving…") }
                        } else {
                            Text("Save changes")
                        }
                    }
                    .buttonStyle(.primary)
                    .disabled(model.isSubmitting)
                    Text("Changes apply from this month on. Earlier months and paid bills keep their details.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(20)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Theme.background)
            .navigationTitle("Edit recurring expense")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(model.isSubmitting) }
                ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("Done") { focus = nil; hideKeyboard() } }
            }
            .interactiveDismissDisabled(model.isSubmitting)
            .task { if !data.isLoaded { await data.load() } }
        }
    }

    /// Active accounts, plus the current default if it was archived since.
    private var paidFromOptions: [Account] {
        var list = data.activeAccounts
        if let id = model.defaultAccountId, !list.contains(where: { $0.id == id }), let a = data.account(id) { list.append(a) }
        return list
    }

    private var schedule: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("When is it due?").font(.subheadline.weight(.semibold))
            VStack(spacing: 0) {
                HStack {
                    Text("Repeats")
                    Spacer()
                    Text("Every month").foregroundStyle(.secondary)
                }
                .padding(14)
                Divider().padding(.leading, 14)
                HStack {
                    Text("Due on the")
                    Spacer()
                    Picker("Due day", selection: $model.dueDay) {
                        ForEach(1...31, id: \.self) { Text(RecurringText.ordinal($0)).tag($0) }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }
                .padding(.horizontal, 14).padding(.vertical, 6)
            }
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
            fieldError(.dueDay)
            if model.dueDay > 28 {
                Text("In shorter months it's due on the last day of the month.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func fieldError(_ f: RecurringFormViewModel.Field) -> some View {
        if let message = model.fieldErrors[f] {
            Label(message, systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(Theme.expense)
        }
    }

    private func field<Content: View>(_ title: String, _ f: RecurringFormViewModel.Field, @ViewBuilder content: () -> Content) -> some View {
        let hasError = model.fieldErrors[f] != nil
        return VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline.weight(.semibold))
            content()
                .padding(14)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                    .strokeBorder(hasError ? Theme.expense : .clear, lineWidth: 1))
            fieldError(f)
        }
    }
}
