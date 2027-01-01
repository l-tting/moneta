import SwiftUI

@MainActor
@Observable
final class CashflowViewModel {
    var month: YearMonth
    var dashboard: Dashboard?
    /// The browsed month's recurring payments and server-computed totals.
    /// Obligations only: never part of income, expenses or balances.
    var recurring: RecurringMonth?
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
            // Secondary: a failure here doesn't block the summary.
            recurring = try? await api.recurringMonth(month)
        } catch {
            errorMessage = error.userMessage
        }
    }

    func shift(_ n: Int, api: MonetaAPI) async {
        month = month.adding(months: n)
        await load(api: api)
    }

    /// Share of the month's income spent, in whole percent (integer maths);
    /// nil when there was no income.
    static func spentShare(income: Int64, expenses: Int64) -> Int64? {
        guard income > 0, expenses >= 0 else { return nil }
        let (scaled, overflow) = expenses.multipliedReportingOverflow(by: 100)
        return overflow ? nil : scaled / income
    }
}

/// Cashflow: record and review money coming in and going out. + Income and
/// + Expense open the existing transaction form (Expense keeps its One-off /
/// Recurring selector); figures come from the dashboard API (transfers and
/// opening balances excluded, as everywhere). The full history stays on
/// Activity, so nothing here repeats it.
struct CashflowView: View {
    /// Switches to the Activity tab (the full transaction history).
    var onOpenActivity: (() -> Void)?
    @Environment(AppData.self) private var data
    @State private var model = CashflowViewModel()
    @State private var path = NavigationPath()

    var body: some View {
        NavigationStack(path: $path) {
            PrimaryScroll(title: "Cashflow", subtitle: "Money coming in and going out") {
                actions
                if let error = model.errorMessage {
                    ErrorBanner(message: error) { Task { await model.load(api: data.api) } }
                }
                if let d = model.dashboard {
                    summary(d)
                    spending(d)
                } else if model.isLoading {
                    RoundedRectangle(cornerRadius: Radius.card).fill(.quaternary).frame(height: 180)
                }
                recurring
                footnote
            }
            .refreshable { await model.load(api: data.api) }
            .task(id: data.revision) { await model.load(api: data.api) }
            .navigationTitle("Cashflow")
            .navigationDestination(for: BillsRoute.self) { _ in RecurringScreen() }
            .transactionComposerDestination()
        }
    }

    // MARK: Actions

    private var actions: some View {
        HStack(spacing: Spacing.m) {
            actionTile("Income", "arrow.down.left", Theme.income) { path.append(ComposeRoute(type: .income)) }
            actionTile("Expense", "arrow.up.right", Theme.expense) { path.append(ComposeRoute(type: .expense)) }
        }
    }

    private func actionTile(_ title: String, _ symbol: String, _ tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: Spacing.m) {
                Image(systemName: symbol)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(tint)
                    .frame(width: 32, height: 32)
                    .background(tint.opacity(0.14), in: Circle())
                Text("+ \(title)").font(.headline).foregroundStyle(.primary)
                    .lineLimit(1).minimumScaleFactor(0.8)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Spacing.m)
            .frame(maxWidth: .infinity, minHeight: 64)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
        }
        .buttonStyle(.pressable)
        .accessibilityLabel("Add \(title.lowercased())")
    }

    // MARK: Summary

    private func summary(_ d: Dashboard) -> some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            MonthHeader(title: model.month == model.currentMonth ? "This month" : model.month.displayName,
                        canGoForward: model.canGoForward) { n in
                Task { await model.shift(n, api: data.api) }
            }
            MonthSummaryCard(income: d.monthlyIncome, expenses: d.monthlyExpenses, net: d.netCashFlow,
                             currency: d.currency,
                             footnote: CashflowViewModel.spentShare(income: d.monthlyIncome, expenses: d.monthlyExpenses)
                                 .map { "You spent \($0)% of the money that came in." })
        }
    }

    // MARK: Spending by category

    @ViewBuilder
    private func spending(_ d: Dashboard) -> some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            SectionHeader(title: "Spending by category")
            Group {
                if d.spendingByCategory.isEmpty {
                    Text("No spending recorded for this month.")
                        .font(.subheadline).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    SpendingChart(items: d.spendingByCategory, total: d.monthlyExpenses, currency: d.currency)
                }
            }
            .padding(Spacing.l)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
        }
    }

    // MARK: Recurring expenses

    /// The month's bills by status (server totals) and the way into the
    /// existing Recurring Expenses management screen.
    private var recurring: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            SectionHeader(title: "Recurring expenses", actionTitle: "Manage") { path.append(BillsRoute()) }
            Button { path.append(BillsRoute()) } label: {
                VStack(spacing: 0) {
                    if let r = model.recurring, !r.payments.filter({ $0.status != .cancelled }).isEmpty {
                        statusRow("Paid", r.totals.paid, Theme.paid, "checkmark.circle.fill", r.currency)
                        Divider().padding(.leading, 52)
                        statusRow("Pending", r.totals.pending, Theme.pending, "clock", r.currency)
                        Divider().padding(.leading, 52)
                        statusRow("Overdue", r.totals.overdue, Theme.overdue, "exclamationmark.circle.fill", r.currency)
                    } else {
                        HStack(spacing: Spacing.m) {
                            IconBadge(symbol: "arrow.triangle.2.circlepath", size: 32)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Rent, internet, subscriptions").font(.body).foregroundStyle(.primary)
                                Text("Track monthly bills and mark them paid.").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: Spacing.s)
                            Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, Spacing.l)
                        .frame(minHeight: Spacing.row)
                    }
                }
                .padding(.vertical, Spacing.xs)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
            }
            .buttonStyle(.pressable)
            .accessibilityLabel("Recurring expenses")
            .accessibilityHint("Opens recurring expense management")
            Text("Bills are reminders until you mark them paid; only a payment records an expense.")
                .font(.caption).foregroundStyle(.secondary)
                .padding(.horizontal, Spacing.xs)
        }
    }

    private func statusRow(_ title: String, _ amount: Int64, _ tint: Color, _ symbol: String, _ currency: String) -> some View {
        HStack(spacing: Spacing.m) {
            Image(systemName: symbol).foregroundStyle(tint).frame(width: 24)
            Text(title).font(.subheadline).foregroundStyle(.primary)
            Spacer()
            AmountText(minor: amount, currency: currency, font: .amount(15, weight: .medium))
        }
        .padding(.horizontal, Spacing.l)
        .frame(minHeight: 48)
    }

    // MARK: Footnote

    private var footnote: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Text("Transfers between your accounts aren't income or expenses, so they're not counted here.")
                .font(.footnote).foregroundStyle(.secondary)
            if let onOpenActivity {
                Button("See all transactions in Activity", action: onOpenActivity)
                    .font(.footnote.weight(.medium))
            }
        }
        .padding(.horizontal, Spacing.xs)
    }
}
