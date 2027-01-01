import Charts
import SwiftUI

@MainActor
@Observable
final class WealthViewModel {
    var dashboard: Dashboard?
    var investments: InvestmentOverview?
    var showArchived = false
    var isLoading = false
    var errorMessage: String?

    func load(api: MonetaAPI) async {
        isLoading = true
        defer { isLoading = false }
        do {
            async let d = api.dashboard(month: nil)
            async let i = api.investments(status: showArchived ? "archived" : "active")
            (dashboard, investments) = try await (d, i)
            errorMessage = nil
        } catch {
            errorMessage = error.userMessage
        }
    }
}

/// Wealth: the longer-term financial position (D41), in four sections:
/// Investments (grouped by type), Savings, Debts and receivables, Assets and
/// liabilities. Every figure comes from the server (each ledger account
/// counted once: total assets = everyday accounts + investments), and
/// investments are never mixed into everyday accounts. Savings goals, an
/// emergency fund, debts and receivables have no backend yet, so they are
/// labelled "Not tracked yet" with no figures.
struct WealthView: View {
    @Environment(AppData.self) private var data
    @State private var model = WealthViewModel()
    @State private var showAddInvestment = false

    var body: some View {
        NavigationStack {
            PrimaryScroll(title: "Wealth", subtitle: "Your longer-term financial position") {
                if let error = model.errorMessage {
                    ErrorBanner(message: error) { Task { await model.load(api: data.api) } }
                }
                if let d = model.dashboard {
                    headline(d)
                } else if model.isLoading {
                    RoundedRectangle(cornerRadius: Radius.card).fill(.quaternary).frame(height: 150)
                }
                investments
                notTracked("Savings", rows: [
                    ("Savings", "banknote"), ("Savings goals", "target"), ("Emergency fund", "cross.case"),
                ], footer: "Savings accounts, goals and an emergency fund aren't tracked in Moneta yet.")
                notTracked("Debts and receivables", rows: [
                    ("Money you owe", "arrow.up.forward.circle"), ("Money owed to you", "arrow.down.backward.circle"),
                ], footer: "Loans, debts and money owed to you aren't tracked in Moneta yet.")
                if let d = model.dashboard { assetsAndLiabilities(d) }
            }
            .refreshable { await model.load(api: data.api) }
            .task(id: data.revision) { await model.load(api: data.api) }
            .onChange(of: model.showArchived) { Task { await model.load(api: data.api) } }
            .navigationTitle("Wealth")
            .sheet(isPresented: $showAddInvestment) { AddInvestmentView() }
            .navigationDestination(for: InvestmentRoute.self) { InvestmentDetailView(investmentID: $0.id) }
            .navigationDestination(for: Transaction.self) { TransactionDetailView(transactionID: $0.id) }
            .navigationDestination(for: AccountsRoute.self) { _ in AccountsScreen() }
            .navigationDestination(for: UUID.self) { AccountDetailView(accountID: $0) }
        }
    }

    // MARK: Net worth headline

    private func headline(_ d: Dashboard) -> some View {
        VStack(alignment: .leading, spacing: Spacing.l) {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text("Net worth").font(.subheadline.weight(.medium)).foregroundStyle(.white.opacity(0.8))
                AmountText(minor: d.netWorth, currency: d.currency, font: Typography.heroAmount, tint: .white)
                    .accessibilityLabel("Net worth \(MoneyFormatter.format(d.netWorth, currency: d.currency))")
            }
            Rectangle().fill(.white.opacity(0.15)).frame(height: 1)
            HStack(spacing: Spacing.l) {
                stat("Assets", d.totalAssets, d.currency)
                stat("Liabilities", d.totalLiabilities, d.currency)
                stat("Invested", d.investmentValue, d.currency)
            }
        }
        .padding(Spacing.xl)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.heroGradient, in: RoundedRectangle(cornerRadius: Radius.card + 4, style: .continuous))
    }

    private func stat(_ title: String, _ amount: Int64, _ currency: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.white.opacity(0.7))
            Text(MoneyFormatter.format(amount, currency: currency))
                .font(.amount(14, weight: .semibold)).foregroundStyle(.white)
                .lineLimit(1).minimumScaleFactor(0.6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    // MARK: Investments

    @ViewBuilder
    private var investments: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            SectionHeader(title: "Investments", actionTitle: "Add") { showAddInvestment = true }
            if let o = model.investments {
                if o.investments.isEmpty && !model.showArchived {
                    EmptyStateView(style: .featured, symbol: "chart.line.uptrend.xyaxis", title: "No investments yet",
                                   message: "Add a money market fund, T-Bill, bond, stocks or an ETF. Record what you put in and update its value from your statements.",
                                   actionTitle: "Add investment") { showAddInvestment = true }
                        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
                } else {
                    if !model.showArchived {
                        HStack(alignment: .firstTextBaseline) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Current value").font(.caption).foregroundStyle(.secondary)
                                AmountText(minor: o.totalValue, currency: o.currency, font: .amount(20, weight: .bold))
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 2) {
                                Text("Gain / loss").font(.caption).foregroundStyle(.secondary)
                                GainLabel(gain: o.totalGainLoss, base: o.totalNetContributions, currency: o.currency)
                            }
                        }
                        .padding(.horizontal, Spacing.xs)
                        AllocationBar(investments: o.investments, currency: o.currency)
                    }
                    if o.investments.isEmpty {
                        Text("No archived investments.").font(.subheadline).foregroundStyle(.secondary)
                            .padding(.horizontal, Spacing.xs)
                    } else {
                        // Grouped by type, in the order of InvestmentKind.
                        ForEach(InvestmentKind.allCases) { kind in
                            let group = o.investments.filter { $0.kind == kind }
                            if !group.isEmpty {
                                VStack(alignment: .leading, spacing: Spacing.s) {
                                    Text(kind.groupTitle)
                                        .font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                                        .padding(.horizontal, Spacing.xs)
                                        .accessibilityAddTraits(.isHeader)
                                    RowGroup(items: group, dividerInset: 68) { inv in
                                        NavigationLink(value: InvestmentRoute(id: inv.id)) {
                                            InvestmentRow(investment: inv)
                                                .padding(.horizontal, Spacing.l)
                                                .frame(minHeight: Spacing.row + 4)
                                                .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                    }
                }
                Button(model.showArchived ? "Show active investments" : "Show archived investments") {
                    model.showArchived.toggle()
                }
                .font(.footnote.weight(.medium))
                .padding(.horizontal, Spacing.xs)
            } else if model.isLoading {
                Card { ForEach(0..<2, id: \.self) { _ in SkeletonRow() } }
            }
        }
    }

    // MARK: Not tracked yet

    /// A section with no backend yet: names what belongs here, with no figures.
    private func notTracked(_ title: String, rows: [(String, String)], footer: String) -> some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            SectionHeader(title: title)
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    HStack(spacing: Spacing.m) {
                        IconBadge(symbol: row.1, tint: .secondary, size: 32)
                        Text(row.0).foregroundStyle(.primary)
                        Spacer(minLength: Spacing.s)
                        Text("Not tracked yet").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, Spacing.l)
                    .frame(minHeight: 52)
                    .accessibilityElement(children: .combine)
                    if index < rows.count - 1 { Divider().padding(.leading, 60) }
                }
            }
            .padding(.vertical, Spacing.xs)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
            Text(footer).font(.caption).foregroundStyle(.secondary).padding(.horizontal, Spacing.xs)
        }
    }

    // MARK: Assets and liabilities

    private func assetsAndLiabilities(_ d: Dashboard) -> some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            SectionHeader(title: "Assets and liabilities")
            VStack(spacing: 0) {
                NavigationLink(value: AccountsRoute()) {
                    breakdownRow("Everyday accounts", d.liquidBalance, d.currency, symbol: "wallet.pass", chevron: true)
                }
                .buttonStyle(.plain)
                Divider().padding(.leading, 60)
                breakdownRow("Investments", d.investmentValue, d.currency, symbol: "chart.line.uptrend.xyaxis")
                Divider().padding(.leading, Spacing.l)
                totalRow("Total assets", d.totalAssets, d.currency)
                Divider().padding(.leading, Spacing.l)
                totalRow("Liabilities", d.totalLiabilities, d.currency, negative: true)
                Divider().padding(.leading, Spacing.l)
                HStack {
                    Text("Net worth").font(.subheadline.weight(.semibold))
                    Spacer()
                    AmountText(minor: d.netWorth, currency: d.currency, font: .amount(15, weight: .bold))
                }
                .padding(.horizontal, Spacing.l)
                .frame(minHeight: 48)
                .accessibilityElement(children: .combine)
            }
            .padding(.vertical, Spacing.xs)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))

            Text("Net worth is total assets minus liabilities. Each balance is counted once, so investments aren't double-counted. Liabilities stay at zero until debts can be tracked.")
                .font(.caption).foregroundStyle(.secondary)
                .padding(.horizontal, Spacing.xs)
        }
    }

    private func breakdownRow(_ title: String, _ amount: Int64, _ currency: String, symbol: String, chevron: Bool = false) -> some View {
        HStack(spacing: Spacing.m) {
            IconBadge(symbol: symbol, size: 32)
            Text(title).foregroundStyle(.primary).lineLimit(1).minimumScaleFactor(0.8)
            Spacer(minLength: Spacing.s)
            AmountText(minor: amount, currency: currency, font: .amount(15, weight: .semibold))
            if chevron {
                Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, Spacing.l)
        .frame(minHeight: 56)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private func totalRow(_ title: String, _ amount: Int64, _ currency: String, negative: Bool = false) -> some View {
        HStack {
            Text(title).font(.subheadline).foregroundStyle(.secondary)
            Spacer()
            AmountText(minor: negative && amount != 0 ? -amount : amount, currency: currency,
                       font: .amount(15, weight: .medium))
        }
        .padding(.horizontal, Spacing.l)
        .frame(minHeight: 48)
        .accessibilityElement(children: .combine)
    }
}

extension InvestmentKind {
    /// Heading for a group of investments of this kind.
    var groupTitle: String {
        switch self {
        case .mmf: return "Money Market Funds"
        case .treasuryBill: return "Treasury Bills"
        case .treasuryBond: return "Treasury Bonds"
        case .stock: return "Stocks"
        case .etf: return "ETFs"
        case .otherInvestment: return "Other investments"
        }
    }
}

/// One investment in a list: type, name, provider, value and gain.
struct InvestmentRow: View {
    let investment: Investment

    var body: some View {
        HStack(spacing: Spacing.m) {
            IconBadge(symbol: investment.kind.symbol, tint: Theme.investment, size: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(investment.name).font(.body.weight(.medium)).foregroundStyle(.primary).lineLimit(1)
                Text([investment.kind.shortName, investment.institution].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: Spacing.s)
            VStack(alignment: .trailing, spacing: 2) {
                AmountText(minor: investment.currentValue, currency: investment.currency, font: .amount(15, weight: .semibold))
                if investment.lastValuation != nil || investment.gainLoss != 0 {
                    GainLabel(gain: investment.gainLoss, base: investment.netContributions, currency: investment.currency,
                              font: .amount(12, weight: .semibold))
                } else {
                    Text("Not valued yet").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// How the portfolio's current value splits across investment types: one
/// stacked bar and a legend. Uses the values the server returned (display
/// only; nothing is recalculated). Hidden when there is nothing to show.
struct AllocationBar: View {
    let investments: [Investment]
    let currency: String

    private struct Slice: Identifiable {
        let kind: InvestmentKind
        let value: Int64
        var id: String { kind.rawValue }
    }

    /// One teal family (the brand accent) in steps, so no new colours.
    private static func color(_ index: Int) -> Color {
        Theme.accent.opacity([1.0, 0.75, 0.55, 0.4, 0.28, 0.18][index % 6])
    }

    private var slices: [Slice] {
        InvestmentKind.allCases.compactMap { kind in
            let v = investments.filter { $0.kind == kind && $0.currentValue > 0 }.reduce(Int64(0)) { $0 + $1.currentValue }
            return v > 0 ? Slice(kind: kind, value: v) : nil
        }
    }

    var body: some View {
        let items = slices
        let total = items.reduce(Int64(0)) { $0 + $1.value }
        if items.count >= 1, total > 0 {
            VStack(alignment: .leading, spacing: Spacing.m) {
                Chart(Array(items.enumerated()), id: \.element.id) { index, s in
                    BarMark(x: .value("Value", Double(s.value)), y: .value("Portfolio", "all"))
                        .foregroundStyle(Self.color(index))
                }
                .chartXAxis(.hidden)
                .chartYAxis(.hidden)
                .chartLegend(.hidden)
                .frame(height: 14)
                .clipShape(Capsule())
                .accessibilityHidden(true)
                VStack(spacing: 8) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, s in
                        HStack(spacing: 8) {
                            Circle().fill(Self.color(index)).frame(width: 8, height: 8)
                            Text(s.kind.groupTitle).font(.subheadline)
                            Spacer()
                            Text("\(s.value * 100 / total)%").font(.caption).foregroundStyle(.secondary)
                            AmountText(minor: s.value, currency: currency, font: .amount(14, weight: .medium))
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            .padding(Spacing.l)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
        }
    }
}
