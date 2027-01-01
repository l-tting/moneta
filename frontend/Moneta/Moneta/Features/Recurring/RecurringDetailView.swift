import SwiftUI
import UIKit

@MainActor
@Observable
final class RecurringDetailViewModel {
    let expenseID: UUID
    /// The month the user came from (its payment is shown first).
    let month: YearMonth
    var detail: RecurringExpenseDetail?
    var isLoading = false
    var isWorking = false
    var errorMessage: String?

    init(expenseID: UUID, month: YearMonth?) {
        self.expenseID = expenseID
        self.month = month ?? YearMonth(LocalDate.today())
    }

    var selected: RecurringPayment? { detail?.payments.first { $0.month == month.description } }
    /// Previous payments: months before the selected one, newest first
    /// ("YYYY-MM" strings sort chronologically).
    var history: [RecurringPayment] { detail?.payments.filter { $0.month < month.description } ?? [] }
    var unpaid: [RecurringPayment] { detail?.payments.filter { $0.status.isUnpaid || $0.status == .skipped } ?? [] }

    func load(api: MonetaAPI) async {
        isLoading = true
        defer { isLoading = false }
        do {
            detail = try await api.recurringExpense(expenseID)
            errorMessage = nil
        } catch {
            errorMessage = error.userMessage
        }
    }

    private func run(_ op: () async throws -> RecurringExpenseDetail) async -> Bool {
        isWorking = true
        defer { isWorking = false }
        do {
            detail = try await op()
            errorMessage = nil
            Haptics.success()
            return true
        } catch {
            errorMessage = error.userMessage
            Haptics.error()
            return false
        }
    }

    func setPaused(_ paused: Bool, api: MonetaAPI) async -> Bool {
        guard let e = detail?.expense else { return false }
        return await run {
            paused ? try await api.pauseRecurringExpense(e.id, version: e.version)
                   : try await api.resumeRecurringExpense(e.id, version: e.version)
        }
    }

    func remove(api: MonetaAPI) async -> Bool {
        guard let e = detail?.expense else { return false }
        return await run { try await api.removeRecurringExpense(e.id, version: e.version) }
    }

    /// Turns one reminder (7 or 3 days before) on or off. Notes are sent
    /// unchanged (the PATCH clears omitted notes).
    func setReminder(_ days: Int, on: Bool, api: MonetaAPI) async -> Bool {
        guard let e = detail?.expense else { return false }
        var chosen = Set(e.reminderDays)
        if on { chosen.insert(days) } else { chosen.remove(days) }
        let ordered = [7, 3].filter { chosen.contains($0) }
        return await run {
            try await api.updateRecurringExpense(e.id, UpdateRecurringExpenseRequest(
                notes: e.notes, reminderDays: ordered, version: e.version))
        }
    }
}

/// One recurring expense: a compact header (tap to expand) and, when
/// expanded, its details and actions. Actions sit outside the header's
/// button, so using them never collapses the card.
struct RecurringExpenseCard: View {
    let expense: RecurringExpense
    /// This expense's payment in the selected month, if it has one.
    let payment: RecurringPayment?
    let month: YearMonth
    let isExpanded: Bool
    let onToggle: () -> Void
    @Environment(AppData.self) private var data
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            Button(action: onToggle) { header }
                .buttonStyle(.plain)
                .accessibilityHint(isExpanded ? "Collapses details" : "Shows details and actions")
            if isExpanded {
                Divider().padding(.horizontal, 16)
                RecurringExpenseDetails(expenseID: expense.id, month: month)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
            }
        }
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
    }

    private var status: RecurringPaymentStatus? {
        if let payment { return payment.status }
        return expense.status == .paused ? .skipped : nil
    }

    private var header: some View {
        HStack(spacing: 12) {
            IconBadge(symbol: data.category(expense.categoryId)?.icon ?? "arrow.triangle.2.circlepath",
                      tint: .secondary, size: 34)
            VStack(alignment: .leading, spacing: 3) {
                Text(expense.name).font(.body.weight(.semibold)).foregroundStyle(.primary).lineLimit(1)
                Text(dueText).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 3) {
                AmountText(minor: payment?.paidAmount ?? payment?.expectedAmount ?? expense.amount,
                           currency: expense.currency, font: .amount(15, weight: .semibold))
                if let status { RecurringStatusBadge(status: status) }
                else { Text("Not due").font(.caption).foregroundStyle(.secondary) }
            }
            Image(systemName: "chevron.down")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
                .rotationEffect(.degrees(isExpanded ? 180 : 0))
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(minHeight: 64)
        .contentShape(Rectangle())
        .opacity(expense.status == .paused ? 0.7 : 1)
    }

    /// "Due 4 Jan" for the selected month, else the monthly rule.
    private var dueText: String {
        if let payment { return "Due \(payment.dueDate.date().formatted(.dateTime.day().month(.abbreviated)))" }
        return "Due on the \(RecurringText.ordinal(expense.dueDay)) monthly"
    }
}

/// The expanded part of a card: the selected month's payment, reminders,
/// history and actions. Loads the expense's detail when it appears; all
/// changes go through RecurringDetailViewModel and the existing API.
struct RecurringExpenseDetails: View {
    @Environment(AppData.self) private var data
    @State private var model: RecurringDetailViewModel
    @State private var editing = false
    @State private var paying: RecurringPayment?
    @State private var confirmRemove = false
    @State private var confirmPause = false
    @State private var showAllHistory = false

    init(expenseID: UUID, month: YearMonth) {
        _model = State(initialValue: RecurringDetailViewModel(expenseID: expenseID, month: month))
    }

    private let historyPreview = 4

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let error = model.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote).foregroundStyle(Theme.expense)
            }
            if let d = model.detail {
                selectedMonth(d.expense)
                paidFrom(d.expense)
                reminders(d.expense)
                history
                if let notes = d.expense.notes, !notes.isEmpty {
                    Text(notes).font(.footnote).foregroundStyle(.secondary)
                }
                actions(d.expense)
            } else {
                HStack { Spacer(); ProgressView(); Spacer() }.padding(.vertical, 12)
            }
        }
        .padding(16)
        .task(id: data.revision) {
            await model.load(api: data.api)
            await data.reminders.refreshPermission()
        }
        .sheet(isPresented: $editing) { if let e = model.detail?.expense { RecurringFormView(expense: e) } }
        .sheet(item: $paying) { PayRecurringView(payment: $0) }
        .confirmationDialog("Remove \(model.detail?.expense.name ?? "this expense")?",
                            isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove", role: .destructive) {
                Task { if await model.remove(api: data.api) { await data.didChange() } }
            }
        } message: {
            Text(removeMessage)
        }
        .confirmationDialog("Pause \(model.detail?.expense.name ?? "this expense")?",
                            isPresented: $confirmPause, titleVisibility: .visible) {
            Button("Pause") { Task { if await model.setPaused(true, api: data.api) { await data.didChange() } } }
        } message: {
            Text("This month's payment stays. Later months won't be due, and you won't get reminders, until you resume.")
        }
    }

    private var removeMessage: String {
        let n = model.unpaid.count
        let unpaidText = n == 0 ? "" : " \(n) unpaid payment\(n == 1 ? "" : "s") will be cancelled."
        return "It stops repeating and reminders stop. Payments you've made stay in your history and accounts.\(unpaidText)"
    }

    /// The saved default "Paid from" account (changed with Edit).
    @ViewBuilder
    private func paidFrom(_ e: RecurringExpense) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            label("Paid from")
            if let a = data.account(e.defaultAccountId) {
                HStack(spacing: 8) {
                    IconBadge(symbol: a.kind.symbol, size: 24)
                    Text(a.name).font(.subheadline)
                    if a.status == .archived { Text("Archived").font(.caption).foregroundStyle(.secondary) }
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Paid from \(a.name)")
            } else {
                Text("Not set. Choose one with Edit.").font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }

    private func label(_ text: String) -> some View {
        Text(text).font(.caption.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase)
    }

    // MARK: Selected month

    @ViewBuilder
    private func selectedMonth(_ e: RecurringExpense) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            label(model.month.displayName)
            if let p = model.selected {
                HStack {
                    Text(RecurringText.due(p, today: .today())).font(.subheadline)
                    Spacer()
                    if p.status.isUnpaid && e.status != .removed {
                        Button("Mark as paid") { paying = p }
                            .font(.subheadline.weight(.semibold))
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    } else if p.status == .paid, let tx = p.transactionId {
                        NavigationLink(value: PaidTransactionRoute(id: tx)) {
                            Text("View payment").font(.subheadline.weight(.medium))
                        }
                    }
                }
            } else {
                Text("No payment in this month.").font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Reminders

    @ViewBuilder
    private func reminders(_ e: RecurringExpense) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            label("Reminders")
            HStack(spacing: 8) {
                ForEach([7, 3], id: \.self) { days in reminderChip(days, e) }
            }
            if e.status == .paused {
                Text("No reminders while paused.").font(.caption).foregroundStyle(.secondary)
            } else if e.remindersEnabled && data.reminders.permission == .denied {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Notifications are off for Moneta, so reminders can't be delivered. Turn them on in Settings → Notifications → Moneta.")
                        .font(.caption).foregroundStyle(Theme.expense)
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                    .font(.caption.weight(.semibold))
                }
            }
        }
    }

    /// An independent on/off choice for one reminder.
    private func reminderChip(_ days: Int, _ e: RecurringExpense) -> some View {
        let on = e.reminderDays.contains(days)
        return Button {
            Task {
                if !on { await data.reminders.requestPermissionIfNeeded() }
                if await model.setReminder(days, on: !on, api: data.api) { await data.didChange() }
            }
        } label: {
            Label("\(days) days before", systemImage: on ? "checkmark.circle.fill" : "circle")
                .font(.subheadline)
                .foregroundStyle(on ? Theme.accent : .secondary)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(on ? Theme.accent.opacity(0.12) : Theme.fill,
                            in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(model.isWorking)
        .accessibilityLabel("Remind me \(days) days before")
        .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
    }

    // MARK: History

    @ViewBuilder
    private var history: some View {
        let items = model.history
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                label("Payment history")
                VStack(spacing: 0) {
                    ForEach(showAllHistory ? items : Array(items.prefix(historyPreview))) { p in
                        historyRow(p)
                        if p.id != (showAllHistory ? items.last?.id : items.prefix(historyPreview).last?.id) {
                            Divider()
                        }
                    }
                }
                if items.count > historyPreview {
                    Button(showAllHistory ? "Show less" : "Show all \(items.count)") {
                        withAnimation(.snappy(duration: 0.25)) { showAllHistory.toggle() }
                    }
                    .font(.caption.weight(.semibold))
                }
            }
        }
    }

    @ViewBuilder
    private func historyRow(_ p: RecurringPayment) -> some View {
        let row = HStack {
            Text(YearMonth(string: p.month)?.displayName ?? p.month).font(.subheadline).foregroundStyle(.primary)
            Spacer()
            RecurringStatusBadge(status: p.status)
            AmountText(minor: p.paidAmount ?? p.expectedAmount, currency: p.currency, font: .amount(14))
                .foregroundStyle(p.status == .paid ? .primary : .secondary)
        }
        .frame(minHeight: 36)
        if p.status == .paid, let tx = p.transactionId {
            NavigationLink(value: PaidTransactionRoute(id: tx)) { row }.buttonStyle(.plain)
        } else if p.status.isUnpaid {
            Button { paying = p } label: { row }.buttonStyle(.plain)
        } else {
            row
        }
    }

    // MARK: Actions

    private func actions(_ e: RecurringExpense) -> some View {
        HStack(spacing: 8) {
            actionButton("Edit", "pencil") { editing = true }
            if e.status == .active {
                actionButton("Pause", "pause.fill") { confirmPause = true }
            } else {
                actionButton("Resume", "play.fill") {
                    Task { if await model.setPaused(false, api: data.api) { await data.didChange() } }
                }
            }
            actionButton("Remove", "trash", destructive: true) { confirmRemove = true }
        }
        .disabled(model.isWorking)
    }

    private func actionButton(_ title: String, _ symbol: String, destructive: Bool = false,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(destructive ? Theme.expense : Color.primary)
                .frame(maxWidth: .infinity, minHeight: 38)
                .background(Theme.fill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}
