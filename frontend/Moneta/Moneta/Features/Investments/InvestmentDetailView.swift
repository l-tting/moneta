import SwiftUI

@MainActor
@Observable
final class InvestmentDetailViewModel {
    let investmentID: UUID
    var investment: Investment?
    var activity: [Transaction] = []
    var valuations: [InvestmentValuation] = []
    var isLoading = false
    var isWorking = false
    var errorMessage: String?

    init(investmentID: UUID) { self.investmentID = investmentID }

    func load(api: MonetaAPI) async {
        isLoading = true
        defer { isLoading = false }
        do {
            async let inv = api.investment(investmentID)
            async let page = api.transactions(filter: TransactionFilter(accountId: investmentID), limit: 100)
            async let vals = api.valuations(investmentID)
            (investment, activity, valuations) = try await (inv, page.transactions, vals)
            errorMessage = nil
        } catch {
            errorMessage = error.userMessage
        }
    }

    func setArchived(_ archived: Bool, api: MonetaAPI) async -> Bool {
        guard let inv = investment else { return false }
        isWorking = true
        defer { isWorking = false }
        do {
            investment = archived
                ? try await api.archiveInvestment(inv.id, version: inv.version)
                : try await api.unarchiveInvestment(inv.id, version: inv.version)
            errorMessage = nil
            Haptics.success()
            return true
        } catch {
            errorMessage = error.userMessage
            Haptics.error()
            return false
        }
    }
}

struct InvestmentDetailView: View {
    @Environment(AppData.self) private var data
    @State private var model: InvestmentDetailViewModel
    @State private var tab = Tab.activity
    @State private var sheet: Sheet?
    @State private var confirmArchive = false

    enum Tab { case activity, valuations }
    enum Sheet: String, Identifiable { case contribute, withdraw, value, edit; var id: String { rawValue } }

    init(investmentID: UUID) {
        _model = State(initialValue: InvestmentDetailViewModel(investmentID: investmentID))
    }

    var body: some View {
        List {
            if let error = model.errorMessage {
                ErrorBanner(message: error) { Task { await model.load(api: data.api) } }
                    .listRowBackground(Color.clear).listRowInsets(EdgeInsets())
            }
            if let inv = model.investment {
                Section { header(inv) }.listRowBackground(Color.clear).listRowInsets(EdgeInsets())
                Section { stats(inv) }
                if inv.status == .active {
                    Section { actions(inv) }.listRowBackground(Color.clear).listRowInsets(EdgeInsets())
                }
                Section {
                    Picker("Show", selection: $tab) {
                        Text("Activity").tag(Tab.activity)
                        Text("Value history").tag(Tab.valuations)
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear).listRowInsets(EdgeInsets())
                }
                if tab == .activity { activity } else { valuations }
            } else if model.isLoading {
                ForEach(0..<4, id: \.self) { _ in SkeletonRow() }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(model.investment?.name ?? "Investment")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let inv = model.investment {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button { sheet = .edit } label: { Label("Edit", systemImage: "pencil") }
                        if inv.status == .active {
                            Button(role: .destructive) { confirmArchive = true } label: { Label("Archive", systemImage: "archivebox") }
                        } else {
                            Button { Task { if await model.setArchived(false, api: data.api) { await data.didChange() } } } label: {
                                Label("Unarchive", systemImage: "tray.and.arrow.up")
                            }
                        }
                    } label: {
                        if model.isWorking { ProgressView() } else { Image(systemName: "ellipsis.circle") }
                    }
                    .accessibilityLabel("Investment actions")
                }
            }
        }
        .refreshable { await model.load(api: data.api) }
        .task(id: data.revision) { await model.load(api: data.api) }
        .sheet(item: $sheet) { s in
            if let inv = model.investment {
                switch s {
                case .contribute: InvestmentMoveView(investment: inv, direction: .contribute)
                case .withdraw: InvestmentMoveView(investment: inv, direction: .withdraw)
                case .value: ValuationFormView(investment: inv)
                case .edit: EditInvestmentView(investment: inv)
                }
            }
        }
        .confirmationDialog("Archive this investment?", isPresented: $confirmArchive, titleVisibility: .visible) {
            Button("Archive", role: .destructive) {
                Task { if await model.setArchived(true, api: data.api) { await data.didChange() } }
            }
        } message: {
            Text("Only investments with a zero value can be archived. Withdraw the money first; history is kept.")
        }
    }

    private func header(_ inv: Investment) -> some View {
        VStack(spacing: 8) {
            IconBadge(symbol: inv.kind.symbol, tint: Theme.investment, size: 54)
            Text([inv.kind.displayName, inv.institution].compactMap { $0 }.joined(separator: " · "))
                .font(.subheadline).foregroundStyle(.secondary)
            AmountText(minor: inv.currentValue, currency: inv.currency, font: .amount(34, weight: .bold))
            if inv.lastValuation != nil || inv.gainLoss != 0 {
                GainLabel(gain: inv.gainLoss, base: inv.netContributions, currency: inv.currency)
            }
            Group {
                if let last = inv.lastValuation {
                    Text("Last valued \(last.date.date().formatted(date: .abbreviated, time: .omitted))")
                } else {
                    Text("Not valued yet. Update the value from your statement to see gains or losses.")
                }
            }
            .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            if inv.status == .archived {
                Label("Archived", systemImage: "archivebox").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }

    private func stats(_ inv: Investment) -> some View {
        Group {
            LabeledContent("Contributed") { AmountText(minor: inv.contributions, currency: inv.currency, font: .amount(15)) }
            LabeledContent("Withdrawn") { AmountText(minor: inv.withdrawals, currency: inv.currency, font: .amount(15)) }
            LabeledContent("Net invested") { AmountText(minor: inv.netContributions, currency: inv.currency, font: .amount(15)) }
            LabeledContent("Gain / loss") {
                AmountText(minor: inv.gainLoss, currency: inv.currency, font: .amount(15, weight: .semibold),
                           colored: true, showPlus: true)
            }
        }
    }

    private func actions(_ inv: Investment) -> some View {
        HStack(spacing: 10) {
            action("Add money", "plus.circle.fill") { sheet = .contribute }
            action("Withdraw", "arrow.uturn.left.circle.fill") { sheet = .withdraw }
                .disabled(inv.currentValue <= 0)
            action("Update value", "chart.line.uptrend.xyaxis.circle.fill") { sheet = .value }
        }
    }

    private func action(_ title: String, _ symbol: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            VStack(spacing: 6) {
                Image(systemName: symbol).font(.title2).foregroundStyle(Theme.investment)
                Text(title).font(.caption.weight(.semibold)).foregroundStyle(.primary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var activity: some View {
        Section {
            if model.activity.isEmpty {
                Text("No contributions or withdrawals yet.").foregroundStyle(.secondary)
            }
            ForEach(model.activity) { t in
                NavigationLink(value: t) { TransactionRow(transaction: t) }
            }
        } footer: {
            Text("Contributions and withdrawals are transfers: they aren't counted as spending or income.")
        }
    }

    @ViewBuilder
    private var valuations: some View {
        Section {
            if model.valuations.isEmpty {
                Text("No values recorded yet.").foregroundStyle(.secondary)
            }
            ForEach(model.valuations) { v in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(v.valuationDate.date().formatted(date: .abbreviated, time: .omitted)).font(.body.weight(.medium))
                        HStack(spacing: 6) {
                            if v.status == .reversed {
                                Text("Reversed").font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(Theme.separator, in: Capsule())
                            }
                            if v.change == 0 {
                                Text("No change").font(.caption).foregroundStyle(.secondary)
                            } else {
                                AmountText(minor: v.change, currency: model.investment?.currency ?? MoneyFormatter.fallbackCurrency, font: .amount(12), colored: v.status == .active,
                                           showPlus: true, strikethrough: v.status == .reversed)
                            }
                        }
                    }
                    Spacer()
                    AmountText(minor: v.value, currency: model.investment?.currency ?? MoneyFormatter.fallbackCurrency, font: .amount(16), strikethrough: v.status == .reversed)
                }
                .opacity(v.status == .reversed ? 0.6 : 1)
                .accessibilityElement(children: .combine)
            }
        } footer: {
            Text("Each update records the value you entered. To undo one, open it under Activity and reverse it.")
        }
    }
}

// MARK: - Contribute / withdraw

@MainActor
@Observable
final class InvestmentMoveViewModel {
    enum Direction { case contribute, withdraw }

    let investment: Investment
    let direction: Direction
    var amountText = ""
    var accountId: UUID?
    var date = Date()
    var notes = ""
    var isSubmitting = false
    var errorMessage: String?
    var fieldErrors: [String: String] = [:]
    private var keys = IdempotencyKeys<InvestmentMoveRequest>()

    init(investment: Investment, direction: Direction) {
        self.investment = investment
        self.direction = direction
    }

    func makeRequest(today: LocalDate = .today()) -> InvestmentMoveRequest? {
        fieldErrors = [:]
        var amount: Int64 = 0
        do {
            amount = try MoneyFormatter.parse(amountText)
            if amount <= 0 { fieldErrors["amount"] = "Enter an amount greater than zero." }
        } catch {
            fieldErrors["amount"] = TransactionFormViewModel.message(for: error)
        }
        if direction == .withdraw && amount > investment.currentValue {
            fieldErrors["amount"] = "You can withdraw at most \(MoneyFormatter.format(investment.currentValue, currency: investment.currency))."
        }
        if accountId == nil {
            fieldErrors[direction == .contribute ? "from_account_id" : "to_account_id"] = "Choose an account."
        }
        if today < LocalDate(date: date) { fieldErrors["transaction_date"] = "The date can't be in the future." }
        if notes.count > 5000 { fieldErrors["notes"] = "Use at most 5000 characters." }
        guard fieldErrors.isEmpty else { return nil }
        var r = InvestmentMoveRequest(amount: amount, transactionDate: LocalDate(date: date))
        if direction == .contribute { r.fromAccountId = accountId } else { r.toAccountId = accountId }
        let n = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        r.notes = n.isEmpty ? nil : n
        return r
    }

    func submit(api: MonetaAPI) async -> Transaction? {
        guard !isSubmitting, let request = makeRequest() else { return nil }
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }
        do {
            let key = keys.key(for: request)
            let t = direction == .contribute
                ? try await api.contribute(to: investment.id, request, idempotencyKey: key)
                : try await api.withdraw(from: investment.id, request, idempotencyKey: key)
            Haptics.success()
            return t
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

struct InvestmentMoveView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppData.self) private var data
    @State private var model: InvestmentMoveViewModel

    init(investment: Investment, direction: InvestmentMoveViewModel.Direction) {
        _model = State(initialValue: InvestmentMoveViewModel(investment: investment, direction: direction))
    }

    private var isContribution: Bool { model.direction == .contribute }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    MoneyInput(label: "Amount", text: $model.amountText, currency: model.investment.currency,
                               isInvalid: model.fieldErrors["amount"] != nil, autoFocus: true)
                        .padding(.vertical, 10)
                    error("amount")
                } header: {
                    Text(isContribution ? "Add money to \(model.investment.name)" : "Withdraw from \(model.investment.name)")
                } footer: {
                    if !isContribution {
                        Text("Current value: \(MoneyFormatter.format(model.investment.currentValue, currency: model.investment.currency))")
                    }
                }
                Section {
                    Picker(isContribution ? "From" : "To", selection: $model.accountId) {
                        Text("Choose…").tag(UUID?.none)
                        ForEach(data.activeAccounts) { a in
                            Text("\(a.name) · \(MoneyFormatter.format(a.balance, currency: a.currency))").tag(UUID?.some(a.id))
                        }
                    }
                    error(isContribution ? "from_account_id" : "to_account_id")
                    if data.activeAccounts.isEmpty && data.isLoaded {
                        Text("Create an account first in the Accounts tab.").font(.caption).foregroundStyle(.secondary)
                    }
                    DatePicker("Date", selection: $model.date, in: ...Date(), displayedComponents: .date)
                    error("transaction_date")
                    TextField("Notes", text: $model.notes, axis: .vertical).lineLimit(1...4)
                    error("notes")
                } footer: {
                    Text(isContribution
                         ? "This moves money between your own accounts. It isn't spending, and your net worth stays the same."
                         : "This moves money back to your account. It isn't income, and your net worth stays the same.")
                }
                if let message = model.errorMessage {
                    Section { ErrorBanner(message: message) }.listRowBackground(Color.clear).listRowInsets(EdgeInsets())
                }
            }
            .navigationTitle(isContribution ? "Add money" : "Withdraw")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if model.isSubmitting { ProgressView() } else {
                        Button("Record") {
                            Task {
                                if await model.submit(api: data.api) != nil {
                                    await data.didChange()
                                    dismiss()
                                }
                            }
                        }
                        .fontWeight(.semibold)
                    }
                }
            }
            .interactiveDismissDisabled(model.isSubmitting)
            .task {
                if !data.isLoaded { await data.load() }
                if model.accountId == nil { model.accountId = data.activeAccounts.first?.id }
            }
        }
    }

    @ViewBuilder
    private func error(_ key: String) -> some View {
        if let message = model.fieldErrors[key] { Text(message).font(.caption).foregroundStyle(Theme.expense) }
    }
}

// MARK: - Valuation

@MainActor
@Observable
final class ValuationFormViewModel {
    let investment: Investment
    var valueText = ""
    var date = Date()
    var notes = ""
    var isSubmitting = false
    var errorMessage: String?
    var fieldErrors: [String: String] = [:]
    private var keys = IdempotencyKeys<InvestmentValuationRequest>()

    init(investment: Investment) { self.investment = investment }

    /// The change against the current value, when the input parses.
    var change: Int64? {
        guard let v = try? MoneyFormatter.parse(valueText) else { return nil }
        return v - investment.currentValue
    }

    func makeRequest(today: LocalDate = .today()) -> InvestmentValuationRequest? {
        fieldErrors = [:]
        var value: Int64 = 0
        do { value = try MoneyFormatter.parse(valueText) } catch {
            fieldErrors["value"] = AddAccountViewModel.balanceMessage(for: error)
        }
        if today < LocalDate(date: date) { fieldErrors["valuation_date"] = "The date can't be in the future." }
        if notes.count > 5000 { fieldErrors["notes"] = "Use at most 5000 characters." }
        guard fieldErrors.isEmpty else { return nil }
        let n = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        return InvestmentValuationRequest(value: value, valuationDate: LocalDate(date: date), notes: n.isEmpty ? nil : n)
    }

    func submit(api: MonetaAPI) async -> InvestmentValuation? {
        guard !isSubmitting, let request = makeRequest() else { return nil }
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }
        do {
            let v = try await api.recordValuation(investment.id, request, idempotencyKey: keys.key(for: request))
            Haptics.success()
            return v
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

struct ValuationFormView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppData.self) private var data
    @State private var model: ValuationFormViewModel

    init(investment: Investment) { _model = State(initialValue: ValuationFormViewModel(investment: investment)) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    MoneyInput(label: "Current value", text: $model.valueText, currency: model.investment.currency,
                               placeholder: MoneyFormatter.plain(model.investment.currentValue, currency: model.investment.currency),
                               isInvalid: model.fieldErrors["value"] != nil, autoFocus: true)
                        .padding(.vertical, 6)
                    error("value")
                    if let change = model.change {
                        LabeledContent(change == 0 ? "No change" : (change > 0 ? "Gain" : "Loss")) {
                            AmountText(minor: change, currency: model.investment.currency, font: .amount(15),
                                       colored: true, showPlus: true)
                        }
                    }
                } header: {
                    Text("What is \(model.investment.name) worth today?")
                } footer: {
                    Text("Currently \(MoneyFormatter.format(model.investment.currentValue, currency: model.investment.currency)). The difference is recorded as a gain or loss. It isn't income, and it isn't a contribution.")
                }
                Section {
                    DatePicker("As of", selection: $model.date, in: ...Date(), displayedComponents: .date)
                    error("valuation_date")
                    TextField("Notes, e.g. March statement", text: $model.notes, axis: .vertical).lineLimit(1...4)
                    error("notes")
                }
                if let message = model.errorMessage {
                    Section { ErrorBanner(message: message) }.listRowBackground(Color.clear).listRowInsets(EdgeInsets())
                }
            }
            .navigationTitle("Update value")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if model.isSubmitting { ProgressView() } else {
                        Button("Save") {
                            Task {
                                if await model.submit(api: data.api) != nil {
                                    await data.didChange()
                                    dismiss()
                                }
                            }
                        }
                        .fontWeight(.semibold)
                    }
                }
            }
            .interactiveDismissDisabled(model.isSubmitting)
        }
    }

    @ViewBuilder
    private func error(_ key: String) -> some View {
        if let message = model.fieldErrors[key] { Text(message).font(.caption).foregroundStyle(Theme.expense) }
    }
}

// MARK: - Edit

struct EditInvestmentView: View {
    let investment: Investment
    @Environment(\.dismiss) private var dismiss
    @Environment(AppData.self) private var data
    @State private var name: String
    @State private var institution: String
    @State private var saving = false
    @State private var errorMessage: String?

    init(investment: Investment) {
        self.investment = investment
        _name = State(initialValue: investment.name)
        _institution = State(initialValue: investment.institution ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                    LabeledContent("Type", value: investment.kind.displayName)
                    TextField("Provider (optional)", text: $institution)
                }
                if let errorMessage {
                    Section { ErrorBanner(message: errorMessage) }.listRowBackground(Color.clear).listRowInsets(EdgeInsets())
                }
            }
            .navigationTitle("Edit investment")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if saving { ProgressView() } else {
                        Button("Save") { Task { await save() } }.fontWeight(.semibold)
                    }
                }
            }
        }
    }

    private func save() async {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let i = institution.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, n.count <= 100 else { errorMessage = "Enter a name (up to 100 characters)."; return }
        saving = true
        defer { saving = false }
        do {
            _ = try await data.api.updateInvestment(investment.id, UpdateAccountRequest(
                name: n, institution: i.isEmpty ? nil : i, version: investment.version))
            Haptics.success()
            await data.didChange()
            dismiss()
        } catch {
            errorMessage = error.userMessage
            Haptics.error()
        }
    }
}
