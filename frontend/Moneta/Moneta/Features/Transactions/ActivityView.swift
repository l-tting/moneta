import SwiftUI

struct TransactionRow: View {
    let transaction: Transaction
    /// Prefix the subtitle with the date (lists not grouped by day, e.g. Home).
    var showsDate = false
    @Environment(AppData.self) private var data

    private var subtitle: String {
        let base = data.subtitle(for: transaction)
        guard showsDate else { return base }
        let date = transaction.transactionDate.date().formatted(.dateTime.day().month(.abbreviated))
        return base.isEmpty ? date : "\(date) · \(base)"
    }

    var body: some View {
        HStack(spacing: 12) {
            IconBadge(symbol: data.symbol(for: transaction), tint: data.tint(for: transaction))
            VStack(alignment: .leading, spacing: 3) {
                Text(data.title(for: transaction)).font(.body.weight(.medium)).lineLimit(1)
                HStack(spacing: 6) {
                    if transaction.isReversed {
                        Text("Reversed")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Theme.separator, in: Capsule())
                    }
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            AmountText(minor: transaction.signedDisplayAmount, currency: transaction.currency,
                       font: .amount(16), colored: transaction.type != .transfer && !transaction.isReversed,
                       showPlus: transaction.type != .transfer, strikethrough: transaction.isReversed)
                .foregroundStyle(transaction.isReversed ? .secondary : .primary)
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .opacity(transaction.isReversed ? 0.65 : 1)
        .accessibilityElement(children: .combine)
    }
}

@MainActor
@Observable
final class ActivityViewModel {
    var filter = TransactionFilter()
    var search = ""
    private(set) var transactions: [Transaction] = []
    private(set) var nextCursor: String?
    private(set) var isLoading = false
    private(set) var isLoadingMore = false
    var errorMessage: String?
    private var generation = 0

    init(filter: TransactionFilter = TransactionFilter()) { self.filter = filter }

    var effectiveFilter: TransactionFilter {
        var f = filter
        f.query = search
        return f
    }

    /// Groups the loaded page(s) by date, newest first (server order is preserved).
    var sections: [(date: LocalDate, items: [Transaction])] {
        var result: [(LocalDate, [Transaction])] = []
        for t in transactions {
            if let last = result.last, last.0 == t.transactionDate {
                result[result.count - 1].1.append(t)
            } else {
                result.append((t.transactionDate, [t]))
            }
        }
        return result.map { (date: $0.0, items: $0.1) }
    }

    func reload(api: MonetaAPI) async {
        generation += 1
        let gen = generation
        isLoading = true
        defer { if gen == generation { isLoading = false } }
        do {
            let page = try await api.transactions(filter: effectiveFilter, limit: 50)
            guard gen == generation else { return }
            transactions = page.transactions
            nextCursor = page.nextCursor
            errorMessage = nil
        } catch {
            guard gen == generation else { return }
            errorMessage = error.userMessage
        }
    }

    func loadMoreIfNeeded(current: Transaction, api: MonetaAPI) async {
        guard current.id == transactions.last?.id, let cursor = nextCursor, !isLoadingMore else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        let gen = generation
        do {
            let page = try await api.transactions(filter: effectiveFilter, limit: 50, cursor: cursor)
            guard gen == generation else { return }
            let known = Set(transactions.map(\.id))
            transactions += page.transactions.filter { !known.contains($0.id) }
            nextCursor = page.nextCursor
        } catch {
            errorMessage = error.userMessage
        }
    }
}

/// The kinds shown by Activity's selector.
enum ActivityKind: String, CaseIterable, Identifiable {
    case all, income, expenses, transfers
    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "All"
        case .income: return "Income"
        case .expenses: return "Expenses"
        case .transfers: return "Transfers"
        }
    }

    var type: TransactionType? {
        switch self {
        case .all: return nil
        case .income: return .income
        case .expenses: return .expense
        case .transfers: return .transfer
        }
    }

    init(type: TransactionType?) {
        switch type {
        case .income: self = .income
        case .expense: self = .expenses
        case .transfer: self = .transfers
        default: self = .all
        }
    }
}

/// Activity: the transaction history, newest first, with a kind selector,
/// search and a filter sheet for dates, accounts and categories. Also used,
/// fixed to one account, inside AccountDetailView.
struct ActivityView: View {
    /// When set, the list is fixed to this account (account detail).
    var fixedFilter: TransactionFilter?
    @Environment(AppData.self) private var data
    @State private var model: ActivityViewModel
    @State private var showFilters = false

    init(fixedFilter: TransactionFilter? = nil) {
        self.fixedFilter = fixedFilter
        _model = State(initialValue: ActivityViewModel(filter: fixedFilter ?? TransactionFilter()))
    }

    var body: some View {
        if fixedFilter == nil {
            NavigationStack {
                VStack(spacing: 0) {
                    // Fixed top: title, search and kind selector stay in reach.
                    VStack(alignment: .leading, spacing: Spacing.l) {
                        PrimaryHeader(title: "Activity")
                        searchBar
                        Picker("Show", selection: kind) {
                            ForEach(ActivityKind.allCases) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        if hasExtraFilters { activeFilters }
                    }
                    .padding(.horizontal, Spacing.screen)
                    .padding(.bottom, Spacing.s)
                    list(primary: true)
                        .contentMargins(.horizontal, Spacing.screen, for: .scrollContent)
                }
                .background(Theme.background)
                    .toolbar(.hidden, for: .navigationBar)
                    .navigationTitle("Activity")
                    .sheet(isPresented: $showFilters) { TransactionFilterView(filter: $model.filter) }
                    .navigationDestination(for: Transaction.self) { TransactionDetailView(transactionID: $0.id) }
            }
        } else {
            list(primary: false)
        }
    }

    /// Filters beyond the kind selector (dates, account, category).
    private var hasExtraFilters: Bool {
        model.filter.accountId != nil || model.filter.categoryId != nil || model.filter.from != nil || model.filter.to != nil
    }

    private var kind: Binding<ActivityKind> {
        Binding(get: { ActivityKind(type: model.filter.type) }, set: { model.filter.type = $0.type })
    }

    private func list(primary _: Bool) -> some View {
        List {
            if let error = model.errorMessage {
                ErrorBanner(message: error) { Task { await model.reload(api: data.api) } }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
            }
            if model.transactions.isEmpty {
                if model.isLoading {
                    Section { ForEach(0..<6, id: \.self) { _ in SkeletonRow() } }
                } else if model.errorMessage == nil {
                    EmptyStateView(symbol: "tray",
                                   title: model.filter.isActive || !model.search.isEmpty ? "Nothing found" : "No transactions yet",
                                   message: model.filter.isActive || !model.search.isEmpty
                                       ? "Nothing matches your search or filters."
                                       : "Income, expenses and transfers you record appear here.")
                        .listRowBackground(Color.clear)
                }
            }
            ForEach(model.sections, id: \.date) { section in
                Section {
                    ForEach(section.items) { t in
                        NavigationLink(value: t) { TransactionRow(transaction: t) }
                            .task { await model.loadMoreIfNeeded(current: t, api: data.api) }
                    }
                } header: {
                    Text(section.date.date().formatted(.dateTime.weekday(.wide).day().month(.wide)))
                        .font(.footnote.weight(.semibold))
                        .textCase(nil)
                }
            }
            if model.isLoadingMore {
                HStack { Spacer(); ProgressView(); Spacer() }.listRowBackground(Color.clear)
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(Spacing.l)
        .environment(\.defaultMinListRowHeight, Spacing.row)
        .scrollDismissesKeyboard(.immediately)
        .background(Theme.background)
        .scrollContentBackground(.hidden)
        .refreshable { await model.reload(api: data.api) }
        .task(id: TaskKey(filter: model.effectiveFilter, revision: data.revision)) {
            // Debounce typing in the search field.
            if !model.search.isEmpty { try? await Task.sleep(for: .milliseconds(300)) }
            guard !Task.isCancelled else { return }
            await model.reload(api: data.api)
        }
    }

    private var searchBar: some View {
        HStack(spacing: Spacing.s) {
            HStack(spacing: Spacing.s) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search transactions", text: $model.search)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                if !model.search.isEmpty {
                    Button { model.search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, Spacing.m)
            .frame(height: 44)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
            Button { showFilters = true } label: {
                Image(systemName: hasExtraFilters ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                    .font(.title3)
                    .foregroundStyle(hasExtraFilters ? Theme.accent : .secondary)
                    .frame(width: 44, height: 44)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Filters")
            .accessibilityValue(hasExtraFilters ? "On" : "Off")
        }
    }

    /// A one-line summary of the sheet filters, with Clear.
    private var activeFilters: some View {
        let f = model.filter
        var parts: [String] = []
        if let a = data.accountName(f.accountId) { parts.append(a) }
        if let c = data.category(f.categoryId) { parts.append(c.name) }
        if f.from != nil || f.to != nil {
            let from = f.from?.date().formatted(.dateTime.day().month(.abbreviated)) ?? "…"
            let to = f.to?.date().formatted(.dateTime.day().month(.abbreviated)) ?? "today"
            parts.append("\(from) – \(to)")
        }
        return HStack {
            Text(parts.joined(separator: " · ")).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            Spacer()
            Button("Clear") {
                model.filter.accountId = nil
                model.filter.categoryId = nil
                model.filter.from = nil
                model.filter.to = nil
            }
            .font(.footnote.weight(.semibold))
        }
    }

    private struct TaskKey: Hashable {
        let filter: TransactionFilter
        let revision: Int
    }
}

struct TransactionFilterView: View {
    @Binding var filter: TransactionFilter
    @Environment(\.dismiss) private var dismiss
    @Environment(AppData.self) private var data
    @State private var draft = TransactionFilter()
    @State private var useFrom = false
    @State private var useTo = false
    @State private var fromDate = Date()
    @State private var toDate = Date()

    var body: some View {
        NavigationStack {
            Form {
                Section("Account") {
                    Picker("Account", selection: $draft.accountId) {
                        Text("All accounts").tag(UUID?.none)
                        ForEach(data.accounts) { Text($0.name).tag(UUID?.some($0.id)) }
                    }
                }
                Section("Category") {
                    Picker("Category", selection: $draft.categoryId) {
                        Text("All categories").tag(UUID?.none)
                        ForEach(data.categories) { c in
                            Text("\(c.name) (\(c.kind.displayName))").tag(UUID?.some(c.id))
                        }
                    }
                }
                Section("Dates") {
                    Toggle("From", isOn: $useFrom)
                    if useFrom { DatePicker("From", selection: $fromDate, displayedComponents: .date) }
                    Toggle("To", isOn: $useTo)
                    if useTo { DatePicker("To", selection: $toDate, displayedComponents: .date) }
                }
                Section {
                    Button("Clear filters", role: .destructive) {
                        draft = TransactionFilter(type: draft.type)
                        useFrom = false
                        useTo = false
                    }
                }
            }
            .navigationTitle("Filters")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        draft.from = useFrom ? LocalDate(date: fromDate) : nil
                        draft.to = useTo ? LocalDate(date: toDate) : nil
                        filter = draft
                        dismiss()
                    }
                }
            }
            .onAppear {
                draft = filter
                if let from = filter.from { useFrom = true; fromDate = from.date() }
                if let to = filter.to { useTo = true; toDate = to.date() }
            }
        }
    }
}
