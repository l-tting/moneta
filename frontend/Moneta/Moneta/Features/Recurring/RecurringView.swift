import SwiftUI

// Navigation values for recurring screens (distinct from UUID/Transaction
// routes used elsewhere, so stacks never confuse them).
struct BillsRoute: Hashable {}
struct PaidTransactionRoute: Hashable { let id: UUID }


enum RecurringText {
    private static let ordinal: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .ordinal
        return f
    }()

    /// "4th"
    static func ordinal(_ day: Int) -> String { ordinal.string(from: NSNumber(value: day)) ?? "\(day)" }

    /// "Due on the 4th of every month"
    static func schedule(_ dueDay: Int) -> String { "Due on the \(ordinal(dueDay)) of every month" }

    /// Friendly due text relative to today: "Due today", "Due in 3 days", "2 days overdue", "Paid 4 Jan".
    static func due(_ p: RecurringPayment, today: LocalDate) -> String {
        switch p.status {
        case .paid:
            let date = p.paymentDate ?? p.dueDate
            return "Paid \(date.date().formatted(.dateTime.day().month(.abbreviated)))"
        case .skipped:
            return "Skipped while paused"
        case .cancelled:
            return "Cancelled"
        case .pending, .overdue:
            let days = Calendar.current.dateComponents([.day], from: today.date(), to: p.dueDate.date()).day ?? 0
            switch days {
            case 0: return "Due today"
            case 1: return "Due tomorrow"
            case 2...6: return "Due in \(days) days"
            case let d where d < 0: return d == -1 ? "1 day overdue" : "\(-d) days overdue"
            default: return "Due \(p.dueDate.date().formatted(.dateTime.day().month(.abbreviated)))"
            }
        }
    }
}

/// A subtle status indicator: icon + word, coloured only for paid/overdue.
struct RecurringStatusBadge: View {
    let status: RecurringPaymentStatus

    private var tint: Color {
        switch status {
        case .paid: return Theme.paid
        case .overdue: return Theme.overdue
        case .pending: return Theme.pending
        case .skipped, .cancelled: return Theme.textSecondary
        }
    }

    private var symbol: String {
        switch status {
        case .paid: return "checkmark.circle.fill"
        case .overdue: return "exclamationmark.circle.fill"
        case .pending: return "clock"
        case .skipped: return "pause.circle"
        case .cancelled: return "xmark.circle"
        }
    }

    var body: some View {
        Label(status.label, systemImage: symbol)
            .font(.caption.weight(.medium))
            .foregroundStyle(tint)
            .labelStyle(.titleAndIcon)
    }
}

@MainActor
@Observable
final class RecurringScreenModel {
    /// Statuses shown on the cards are for the current month; earlier
    /// months are in each card's payment history.
    let month: YearMonth
    /// Active and paused expenses (removed ones are not listed).
    var expenses: [RecurringExpense] = []
    /// The selected month's payments, for each expense's status.
    var monthPayments: [RecurringPayment] = []
    var isLoading = false
    var hasLoaded = false
    var errorMessage: String?

    init(today: LocalDate = .today()) {
        month = YearMonth(today)
    }

    /// Active first, then paused; each by name (the API's order).
    var sortedExpenses: [RecurringExpense] {
        expenses.filter { $0.status == .active } + expenses.filter { $0.status == .paused }
    }

    func payment(for expense: RecurringExpense) -> RecurringPayment? {
        monthPayments.first { $0.recurringExpenseId == expense.id }
    }

    func load(api: MonetaAPI) async {
        isLoading = true
        defer { isLoading = false }
        do {
            async let all = api.recurringExpenses()
            async let overview = api.recurringMonth(month)
            let (e, o) = try await (all, overview)
            expenses = e
            monthPayments = o.payments
            errorMessage = nil
            hasLoaded = true
        } catch {
            errorMessage = error.userMessage
        }
    }

}

/// The Recurring Expenses list: "+ Add recurring expense" at the top, then
/// every active and paused recurring expense as a foldable card (all start
/// collapsed). Shown in the Add Expense screen's Recurring mode and on the
/// Activity tab's Recurring view; `onAdd` decides how creation opens.
struct RecurringExpensesList: View {
    let onAdd: () -> Void
    @Environment(AppData.self) private var data
    @State private var model = RecurringScreenModel()
    @State private var expanded: Set<UUID> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Button(action: onAdd) { Label("Add recurring expense", systemImage: "plus") }
                .buttonStyle(.primary)

            if let error = model.errorMessage {
                ErrorBanner(message: error) { Task { await model.load(api: data.api) } }
            }
            if !model.hasLoaded && model.isLoading {
                ForEach(0..<3, id: \.self) { _ in
                    RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(.quaternary).frame(height: 68)
                }
            } else if model.hasLoaded && model.expenses.isEmpty {
                EmptyStateView(style: .featured, symbol: "arrow.triangle.2.circlepath", title: "No recurring expenses",
                               message: "Add rent, internet or subscriptions once and track each month.")
            } else {
                LazyVStack(spacing: 10) {
                    ForEach(model.sortedExpenses) { e in
                        RecurringExpenseCard(expense: e, payment: model.payment(for: e), month: model.month,
                                             isExpanded: expanded.contains(e.id)) {
                            withAnimation(Motion.standard) {
                                if expanded.contains(e.id) { expanded.remove(e.id) } else { expanded.insert(e.id) }
                            }
                        }
                    }
                }
            }
        }
        .task(id: data.revision) {
            await model.load(api: data.api)
            #if DEBUG
            // UI review aid: `-MonetaExpandFirst` opens the first card.
            if ProcessInfo.processInfo.arguments.contains("-MonetaExpandFirst"), let first = model.sortedExpenses.first {
                expanded.insert(first.id)
            }
            #endif
        }
    }
}

/// The same list as its own screen, pushed from Home's upcoming bills.
struct RecurringScreen: View {
    @Environment(AppData.self) private var data
    @State private var showAdd = false

    var body: some View {
        ScrollView {
            RecurringExpensesList { showAdd = true }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 24)
        }
        .background(Theme.background)
        .navigationTitle("Recurring Expenses")
        .refreshable { await data.didChange() }
        // Pushes the Add Expense screen (full screen) straight at the recurring fields.
        .navigationDestination(isPresented: $showAdd) {
            TransactionFormView(mode: .create(.expense), presentation: .pushed, startRecurring: true)
        }
        .navigationDestination(for: PaidTransactionRoute.self) { TransactionDetailView(transactionID: $0.id) }
    }
}
