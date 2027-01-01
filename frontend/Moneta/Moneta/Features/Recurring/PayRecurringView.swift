import SwiftUI

@MainActor
@Observable
final class PayRecurringViewModel {
    let payment: RecurringPayment
    var amountText: String
    var accountId: UUID?
    var date = Date()
    var notes = ""
    var isSubmitting = false
    var errorMessage: String?
    var fieldErrors: [String: String] = [:]
    private var keys = IdempotencyKeys<PayRecurringPaymentRequest>()

    /// True when the account was preselected from the bill's saved default.
    private(set) var usesSavedDefault = false

    init(payment: RecurringPayment) {
        self.payment = payment
        amountText = MoneyFormatter.editableText(payment.expectedAmount, currency: payment.currency)
    }

    /// Preselects the bill's saved default account (D42) when it is still an
    /// active account; otherwise the only account, else none (user chooses).
    /// The user can change it for this payment only.
    func applyDefaultAccount(_ active: [Account]) {
        if let d = payment.defaultAccountId, active.contains(where: { $0.id == d }) {
            accountId = d
            usesSavedDefault = true
        } else {
            accountId = TransactionFormViewModel.defaultPaidFrom(active)
        }
    }

    /// Sends the amount only when it differs from the expected one.
    func makeRequest(today: LocalDate = .today()) -> PayRecurringPaymentRequest? {
        fieldErrors = [:]
        var amount: Int64 = 0
        do {
            amount = try MoneyFormatter.parse(amountText)
            if amount <= 0 { fieldErrors["amount"] = "Enter an amount greater than zero." }
        } catch {
            fieldErrors["amount"] = TransactionFormViewModel.message(for: error)
        }
        if accountId == nil { fieldErrors["account_id"] = "Choose the account you paid from." }
        if today < LocalDate(date: date) { fieldErrors["payment_date"] = "The date can't be in the future." }
        if notes.count > 5000 { fieldErrors["notes"] = "Use at most 5000 characters." }
        guard fieldErrors.isEmpty, let accountId else { return nil }
        var r = PayRecurringPaymentRequest(accountId: accountId)
        if amount != payment.expectedAmount { r.amount = amount }
        r.paymentDate = LocalDate(date: date)
        let n = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        r.notes = n.isEmpty ? nil : n
        return r
    }

    func submit(api: MonetaAPI) async -> RecurringPayment? {
        guard !isSubmitting, let request = makeRequest() else { return nil }
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }
        do {
            // The same key is reused for a retry of the same request, so a
            // timeout followed by a retry can never pay twice.
            let paid = try await api.payRecurringPayment(payment.id, request, idempotencyKey: keys.key(for: request))
            Haptics.success()
            return paid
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

struct PayRecurringView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppData.self) private var data
    @State private var model: PayRecurringViewModel

    init(payment: RecurringPayment) { _model = State(initialValue: PayRecurringViewModel(payment: payment)) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    VStack(spacing: 8) {
                        Text(model.payment.name).font(.title3.weight(.semibold))
                        Text("\(YearMonth(string: model.payment.month)?.displayName ?? model.payment.month) · due \(model.payment.dueDate.date().formatted(.dateTime.day().month(.abbreviated)))")
                            .font(.subheadline).foregroundStyle(.secondary)
                        MoneyInput(label: "Amount paid", text: $model.amountText, currency: model.payment.currency,
                                   isInvalid: model.fieldErrors["amount"] != nil)
                            .padding(.top, 6)
                        error("amount")
                        Text("Change the amount if you paid a different figure.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)

                    VStack(alignment: .leading, spacing: 10) {
                        Text("Paid from").font(.subheadline.weight(.semibold))
                        AccountChipPicker(accounts: data.activeAccounts, selection: $model.accountId, tint: Theme.expense)
                        error("account_id")
                        if model.usesSavedDefault {
                            Text(model.accountId == model.payment.defaultAccountId
                                 ? "This bill's usual account. Choose another if you paid from somewhere else."
                                 : "Changed for this payment only. The bill's usual account stays the same.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }

                    VStack(spacing: 0) {
                        DatePicker("Paid on", selection: $model.date, in: ...Date(), displayedComponents: .date)
                            .padding(.horizontal, 14).padding(.vertical, 8)
                        error("payment_date").padding(.horizontal, 14)
                        Divider().padding(.leading, 14)
                        TextField("Notes (optional)", text: $model.notes, axis: .vertical)
                            .lineLimit(1...4).padding(14)
                    }
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))

                    if let message = model.errorMessage { ErrorBanner(message: message) }

                    Button {
                        Task {
                            if await model.submit(api: data.api) != nil {
                                // Paid: its remaining reminders go now, not at the next sync.
                                data.reminders.cancel(paymentID: model.payment.id)
                                await data.didChange()
                                dismiss()
                            }
                        }
                    } label: {
                        if model.isSubmitting {
                            HStack(spacing: 10) { ProgressView().tint(.white); Text("Saving…") }
                        } else {
                            Text("Mark as paid")
                        }
                    }
                    .buttonStyle(.primary)
                    .disabled(model.isSubmitting)

                    Text("This records the expense and takes it from the account you choose.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(20)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Theme.background)
            .navigationTitle("Mark as paid")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(model.isSubmitting) }
            }
            .interactiveDismissDisabled(model.isSubmitting)
            .task {
                if !data.isLoaded { await data.load() }
                if model.accountId == nil { model.applyDefaultAccount(data.activeAccounts) }
            }
        }
    }

    @ViewBuilder
    private func error(_ key: String) -> some View {
        if let message = model.fieldErrors[key] {
            Label(message, systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(Theme.expense)
        }
    }
}
