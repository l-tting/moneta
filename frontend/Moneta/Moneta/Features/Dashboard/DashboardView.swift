import Charts
import SwiftUI

@MainActor
@Observable
final class DashboardViewModel {
    var month: YearMonth
    var dashboard: Dashboard?
    /// Unpaid bills due this month or next (soonest first), independent of
    /// the month being browsed. Obligations only: never part of balances.
    var upcomingBills: [RecurringPayment] = []
    var billsToday: LocalDate = .today()
    var isLoading = false
    var errorMessage: String?

    let currentMonth: YearMonth

    init(today: LocalDate = .today()) {
        currentMonth = YearMonth(today)
        month = currentMonth
    }

    var canGoForward: Bool { month < currentMonth }

    func load(api: MonetaAPI) async {
        isLoading = true
        defer { isLoading = false }
        do {
            dashboard = try await api.dashboard(month: month)
            errorMessage = nil
            // Bills are secondary: a failure here doesn't block the dashboard.
            async let this = try? api.recurringMonth(currentMonth)
            async let next = try? api.recurringMonth(currentMonth.adding(months: 1))
            let months = await [this, next].compactMap { $0 }
            billsToday = months.first?.today ?? .today()
            upcomingBills = months.flatMap(\.payments)
                .filter { $0.status.isUnpaid }
                .sorted { $0.dueDate < $1.dueDate }
        } catch {
            errorMessage = error.userMessage
        }
    }

    func shift(_ n: Int, api: MonetaAPI) async {
        month = month.adding(months: n)
        await load(api: api)
    }
}

/// Home: the financial dashboard (D41). Order: financial overview (available
/// to spend, net worth, Income/Expense/Transfer), My Accounts (See all → Accounts
/// management), this month's summary, upcoming bills, recent activity.
struct DashboardView: View {
    /// Opens the full history (the Activity tab).
    var onSeeAllActivity: (() -> Void)?
    @Environment(AppData.self) private var data
    @Environment(SessionStore.self) private var session
    @State private var model = DashboardViewModel()
    @State private var path = NavigationPath()

    private let recentLimit = 5
    private let billsLimit = 3

    var body: some View {
        NavigationStack(path: $path) {
            PrimaryScroll(title: greeting, subtitle: Date().formatted(.dateTime.weekday(.wide).day().month(.wide)),
                          showsActions: true) {
                if let error = model.errorMessage {
                    ErrorBanner(message: error) { Task { await model.load(api: data.api) } }
                }
                if let d = model.dashboard {
                    VStack(spacing: Spacing.m) {
                        hero(d)
                        quickActions
                    }
                    accounts(d)
                    thisMonth(d)
                    if !model.upcomingBills.isEmpty { upcomingBills }
                    recent(d)
                } else if model.isLoading {
                    loadingPlaceholder
                }
            }
            .refreshable {
                await model.load(api: data.api)
                await data.load()
                await data.inbox.refresh()
            }
            .task(id: data.revision) { await model.load(api: data.api) }
            .navigationTitle("Home")
            .navigationDestination(for: Transaction.self) { TransactionDetailView(transactionID: $0.id) }
            .navigationDestination(for: UUID.self) { AccountDetailView(accountID: $0) }
            .navigationDestination(for: BillsRoute.self) { _ in RecurringScreen() }
            .navigationDestination(for: AccountsRoute.self) { _ in AccountsScreen() }
            .navigationDestination(for: ProfileRoute.self) { _ in ProfileView() }
            .transactionComposerDestination()
            #if DEBUG
            // UI review aids: `-MonetaOpenBills` follows Home → upcoming bills →
            // See all; `-MonetaOpenComposer income|expense|recurring|transfer`
            // opens that form from Home.
            .task {
                let args = ProcessInfo.processInfo.arguments
                guard path.isEmpty else { return }
                if args.contains("-MonetaOpenBills") {
                    try? await Task.sleep(for: .seconds(1))
                    path.append(BillsRoute())
                } else if let i = args.firstIndex(of: "-MonetaOpenComposer"), i + 1 < args.count {
                    try? await Task.sleep(for: .seconds(1))
                    switch args[i + 1] {
                    case "income": path.append(ComposeRoute(type: .income))
                    case "transfer": path.append(ComposeRoute(type: .transfer))
                    case "recurring": path.append(ComposeRoute(type: .expense, startRecurring: true))
                    default: path.append(ComposeRoute(type: .expense))
                    }
                }
            }
            #endif
        }
    }

    /// Opens the full-screen income, expense or transfer form.
    private func compose(_ type: NewTransactionType) { path.append(ComposeRoute(type: type)) }

    private var greeting: String {
        if let name = session.user?.displayName, !name.isEmpty {
            return "Hi, \(name.split(separator: " ").first.map(String.init) ?? name)"
        }
        return "Home"
    }

    // MARK: Hero

    /// Available to spend leads; net worth is secondary; investments and
    /// liabilities are details of net worth (all from the server, which
    /// reads each ledger account once).
    private func hero(_ d: Dashboard) -> some View {
        VStack(alignment: .leading, spacing: Spacing.l) {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text("Available to spend")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white.opacity(0.8))
                Text(MoneyFormatter.format(d.availableToSpend, currency: d.currency))
                    .font(.amount(36, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .accessibilityLabel("Available to spend \(MoneyFormatter.format(d.availableToSpend, currency: d.currency))")
            }
            Rectangle().fill(.white.opacity(0.15)).frame(height: 1)
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Net worth").font(.caption).foregroundStyle(.white.opacity(0.7))
                    Text(MoneyFormatter.format(d.netWorth, currency: d.currency))
                        .font(.amount(17, weight: .semibold)).foregroundStyle(.white)
                        .lineLimit(1).minimumScaleFactor(0.6)
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: Spacing.m)
                Text("incl. \(MoneyFormatter.format(d.investmentValue, currency: d.currency)) invested")
                    .font(.caption).foregroundStyle(.white.opacity(0.7))
                    .lineLimit(1).minimumScaleFactor(0.7)
            }
        }
        .padding(Spacing.xl)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.heroGradient, in: RoundedRectangle(cornerRadius: Radius.card + 4, style: .continuous))
    }

    // MARK: Quick actions

    /// Income and Expense side by side (equal width and height); Transfer on
    /// its own line underneath, spanning the same width as that row. All
    /// three share one button style. The same forms open from Cashflow.
    private var quickActions: some View {
        VStack(spacing: Spacing.m) {
            HStack(spacing: Spacing.m) {
                quick("Income", "arrow.down.left", Theme.income) { compose(.income) }
                quick("Expense", "arrow.up.right", Theme.expense) { compose(.expense) }
            }
            quick("Transfer", "arrow.left.arrow.right", Theme.transfer) { compose(.transfer) }
        }
    }

    private func quick(_ title: String, _ symbol: String, _ tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: Spacing.s) {
                Image(systemName: symbol).font(.subheadline.weight(.bold)).foregroundStyle(tint)
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                    .lineLimit(1).minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, minHeight: 48)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
        }
        .buttonStyle(.pressable)
        .accessibilityLabel("Add \(title.lowercased())")
    }

    // MARK: Accounts

    @ViewBuilder
    private func accounts(_ d: Dashboard) -> some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            SectionHeader(title: "My Accounts", actionTitle: "See all") { path.append(AccountsRoute()) }
            if d.accounts.isEmpty {
                EmptyStateView(style: .featured, symbol: "wallet.pass", title: "No accounts yet",
                               message: "Add your M-Pesa, bank or cash account to start tracking.",
                               actionTitle: "Add account") { path.append(AccountsRoute()) }
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
            } else {
                RowGroup(items: d.accounts, dividerInset: 60) { account in
                    NavigationLink(value: account.id) {
                        HStack(spacing: Spacing.m) {
                            IconBadge(symbol: account.kind.symbol, size: 36)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(account.name).font(Typography.rowTitle).foregroundStyle(.primary).lineLimit(1)
                                Text(account.kind.displayName).font(Typography.caption).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: Spacing.s)
                            AmountText(minor: account.balance, currency: d.currency, font: Typography.rowAmount)
                            Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, Spacing.l)
                        .frame(minHeight: Spacing.row)
                        .contentShape(Rectangle())
                        .accessibilityElement(children: .combine)
                    }
                    .buttonStyle(.pressable)
                }
            }
        }
    }

    // MARK: This month

    private func thisMonth(_ d: Dashboard) -> some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            MonthHeader(title: model.month == model.currentMonth ? "This month" : model.month.displayName,
                        canGoForward: model.canGoForward) { n in
                Task { await model.shift(n, api: data.api) }
            }
            MonthSummaryCard(income: d.monthlyIncome, expenses: d.monthlyExpenses, net: d.netCashFlow,
                             currency: d.currency,
                             footnote: "Budgets aren't tracked in Moneta yet. Spending by category is on Cashflow.")
        }
    }

    // MARK: Recent transactions

    @ViewBuilder
    private func recent(_ d: Dashboard) -> some View {
        let items = Array(d.recentTransactions.prefix(recentLimit))
        VStack(alignment: .leading, spacing: Spacing.m) {
            SectionHeader(title: "Recent", actionTitle: items.isEmpty ? nil : "See all", action: onSeeAllActivity)
            if items.isEmpty {
                EmptyStateView(style: .featured, symbol: "tray", title: "No transactions yet",
                               message: "Record income, an expense or a transfer to get started.")
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
            } else {
                RowGroup(items: items, dividerInset: 68) { t in
                    NavigationLink(value: t) {
                        TransactionRow(transaction: t, showsDate: true).padding(.horizontal, Spacing.l)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: Upcoming bills

    /// The next few unpaid recurring payments; "See all" opens the existing
    /// Recurring Expenses screen. Nothing here affects balances.
    private var upcomingBills: some View {
        let items = Array(model.upcomingBills.prefix(billsLimit))
        return VStack(alignment: .leading, spacing: Spacing.m) {
            SectionHeader(title: "Upcoming bills", actionTitle: "See all") { path.append(BillsRoute()) }
            RowGroup(items: items, dividerInset: 60) { p in
                Button { path.append(BillsRoute()) } label: {
                    HStack(spacing: Spacing.m) {
                        IconBadge(symbol: data.category(p.categoryId)?.icon ?? "arrow.triangle.2.circlepath",
                                  tint: p.status == .overdue ? Theme.expense : .secondary, size: 32)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(p.name).font(.body).foregroundStyle(.primary).lineLimit(1)
                            Text(RecurringText.due(p, today: model.billsToday))
                                .font(.caption).foregroundStyle(p.status == .overdue ? Theme.expense : .secondary)
                        }
                        Spacer(minLength: Spacing.s)
                        VStack(alignment: .trailing, spacing: 3) {
                            AmountText(minor: p.expectedAmount, currency: p.currency, font: Typography.rowAmount)
                            RecurringStatusBadge(status: p.status)
                        }
                    }
                    .padding(.horizontal, Spacing.l)
                    .frame(minHeight: Spacing.row)
                    .contentShape(Rectangle())
                    .accessibilityElement(children: .combine)
                }
                .buttonStyle(.pressable)
            }
        }
    }

    private var loadingPlaceholder: some View {
        VStack(spacing: Spacing.l) {
            RoundedRectangle(cornerRadius: Radius.card).fill(.quaternary).frame(height: 160)
            Card { ForEach(0..<4, id: \.self) { _ in SkeletonRow() } }
        }
    }
}

/// Donut of the month's spending with a ranked legend.
struct SpendingChart: View {
    let items: [CategorySpending]
    let total: Int64
    let currency: String

    private static let fallback: [Color] = [.teal, .orange, .indigo, .pink, .mint, .brown, .cyan, .purple]

    private func color(_ item: CategorySpending, _ index: Int) -> Color {
        Color(hex: item.color) ?? Self.fallback[index % Self.fallback.count]
    }

    var body: some View {
        VStack(spacing: 16) {
            Chart(Array(items.enumerated()), id: \.element.id) { index, item in
                SectorMark(angle: .value("Amount", Double(max(item.amount, 0))),
                           innerRadius: .ratio(0.62), angularInset: 1.5)
                    .cornerRadius(4)
                    .foregroundStyle(color(item, index))
            }
            .chartLegend(.hidden)
            .frame(height: 160)
            .overlay {
                VStack(spacing: 2) {
                    Text("Spent").font(.caption).foregroundStyle(.secondary)
                    Text(MoneyFormatter.format(total, currency: currency)).font(.amount(15, weight: .bold))
                }
            }
            .accessibilityHidden(true)

            VStack(spacing: 10) {
                ForEach(Array(items.prefix(6).enumerated()), id: \.element.id) { index, item in
                    HStack {
                        Circle().fill(color(item, index)).frame(width: 10, height: 10)
                        Text(item.name).font(.subheadline)
                        Spacer()
                        Text(percent(item)).font(.caption).foregroundStyle(.secondary)
                        AmountText(minor: item.amount, currency: currency, font: .amount(14, weight: .medium))
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    private func percent(_ item: CategorySpending) -> String {
        guard total > 0 else { return "" }
        return "\(item.amount * 100 / total)%"
    }
}
