import SwiftUI

@MainActor
@Observable
final class TransactionDetailViewModel {
    let transactionID: UUID
    var detail: TransactionDetail?
    var isLoading = false
    var isReversing = false
    var errorMessage: String?
    private var reverseKeys = IdempotencyKeys<Int64>()

    init(transactionID: UUID) { self.transactionID = transactionID }

    func load(api: MonetaAPI) async {
        isLoading = true
        defer { isLoading = false }
        do {
            detail = try await api.transaction(transactionID)
            errorMessage = nil
        } catch {
            errorMessage = error.userMessage
        }
    }

    func reverse(reason: String, api: MonetaAPI) async -> Bool {
        guard let t = detail?.transaction, !isReversing else { return false }
        isReversing = true
        defer { isReversing = false }
        do {
            let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
            _ = try await api.reverseTransaction(t.id,
                                                 ReverseTransactionRequest(version: t.version, reason: trimmed.isEmpty ? nil : trimmed),
                                                 idempotencyKey: reverseKeys.key(for: t.version))
            Haptics.success()
            await load(api: api)
            return true
        } catch {
            errorMessage = error.userMessage
            Haptics.error()
            return false
        }
    }
}

struct TransactionDetailView: View {
    @Environment(AppData.self) private var data
    @State private var model: TransactionDetailViewModel
    @State private var showCorrect = false
    @State private var confirmReverse = false
    @State private var reverseReason = ""

    init(transactionID: UUID) {
        _model = State(initialValue: TransactionDetailViewModel(transactionID: transactionID))
    }

    var body: some View {
        List {
            if let error = model.errorMessage {
                ErrorBanner(message: error) { Task { await model.load(api: data.api) } }
                    .listRowBackground(Color.clear)
            }
            if let detail = model.detail {
                let t = detail.transaction
                header(t)
                info(t)
                lines(t)
                journal(detail.journalEntries)
                if t.status == .posted {
                    Section {
                        // Investment activity is corrected by reversing and recording again
                        // (valuations can't be edited; see the API contract).
                        if !data.involvesInvestment(t) {
                            Button { showCorrect = true } label: { Label("Correct transaction", systemImage: "pencil") }
                        }
                        Button(role: .destructive) { confirmReverse = true } label: {
                            if model.isReversing { ProgressView() } else {
                                Label("Reverse transaction", systemImage: "arrow.uturn.backward")
                            }
                        }
                        .disabled(model.isReversing)
                    } footer: {
                        if data.involvesInvestment(t) {
                            Text("To change investment activity, reverse it and record it again. The original stays in your history.")
                        } else {
                            Text("Corrections and reversals add new ledger entries; the original record is kept for audit.")
                        }
                    }
                }
            } else if model.isLoading {
                ForEach(0..<4, id: \.self) { _ in SkeletonRow() }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Transaction")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await model.load(api: data.api) }
        .task(id: data.revision) { await model.load(api: data.api) }
        .sheet(isPresented: $showCorrect) {
            if let t = model.detail?.transaction {
                TransactionFormView(mode: .correct(t))
            }
        }
        .alert("Reverse this transaction?", isPresented: $confirmReverse) {
            TextField("Reason (optional)", text: $reverseReason)
            Button("Reverse", role: .destructive) {
                Task {
                    if await model.reverse(reason: reverseReason, api: data.api) { await data.didChange() }
                    reverseReason = ""
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("A reversing entry restores your balances. The transaction stays in your history, marked reversed.")
        }
    }

    private func header(_ t: Transaction) -> some View {
        Section {
            VStack(spacing: 10) {
                IconBadge(symbol: data.symbol(for: t), tint: data.tint(for: t), size: 56)
                AmountText(minor: t.signedDisplayAmount, currency: t.currency, font: .amount(34, weight: .bold),
                           colored: t.type != .transfer && !t.isReversed, showPlus: t.type != .transfer,
                           strikethrough: t.isReversed)
                Text(data.title(for: t)).font(.headline)
                if t.isReversed {
                    Label("Reversed", systemImage: "arrow.uturn.backward.circle.fill")
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        }
    }

    private func info(_ t: Transaction) -> some View {
        Section("Details") {
            LabeledContent("Type", value: typeName(t))
            LabeledContent("Date", value: t.transactionDate.date().formatted(date: .long, time: .omitted))
            switch t.type {
            case .income, .expense, .openingBalance:
                if let a = data.accountName(t.accountId) {
                    LabeledContent(data.investment(t.accountId) != nil ? "Investment" : "Account", value: a)
                }
                if let c = data.category(t.categoryId) { LabeledContent("Category", value: c.name) }
            case .valuation:
                LabeledContent("Investment", value: data.accountName(t.accountId) ?? "—")
                LabeledContent(t.amount >= 0 ? "Gain" : "Loss") {
                    AmountText(minor: t.amount, currency: t.currency, font: .amount(15), colored: true, showPlus: true)
                }
            case .transfer:
                LabeledContent("From", value: data.accountName(t.fromAccountId) ?? "—")
                LabeledContent("To", value: data.accountName(t.toAccountId) ?? "—")
                if let fee = t.feeAmount, fee > 0 {
                    LabeledContent("Fee") { AmountText(minor: fee, currency: t.currency, font: .amount(15)) }
                    if let c = data.category(t.feeCategoryId) { LabeledContent("Fee category", value: c.name) }
                }
            }
            if !t.description.isEmpty { LabeledContent("Description", value: t.description) }
            if let payee = t.payee, !payee.isEmpty { LabeledContent("Payee", value: payee) }
            if let notes = t.notes, !notes.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Notes").foregroundStyle(.secondary).font(.subheadline)
                    Text(notes)
                }
            }
            if let posted = t.postedAt { LabeledContent("Recorded", value: posted.formatted(date: .abbreviated, time: .shortened)) }
            if let reversed = t.reversedAt { LabeledContent("Reversed", value: reversed.formatted(date: .abbreviated, time: .shortened)) }
        }
    }

    private func lines(_ t: Transaction) -> some View {
        Section {
            ForEach(t.lines, id: \.lineNo) { line in
                HStack {
                    Text(lineName(line)).lineLimit(1)
                    Spacer()
                    AmountText(minor: line.amount, currency: line.currency, font: .amount(15), showPlus: true)
                }
            }
        } header: {
            Text("Legs")
        } footer: {
            Text("Account legs: + money in, − money out. Category legs: + income earned or expense incurred.")
        }
    }

    private func lineName(_ line: TransactionLine) -> String {
        if let a = data.accountName(line.accountId) { return a }
        if let c = data.category(line.categoryId) { return c.name }
        return model.detail?.transaction.type == .valuation ? "Investment gains and losses" : "Opening balance equity"
    }

    private func typeName(_ t: Transaction) -> String {
        switch data.transferKind(t) {
        case .contribution: return "Investment contribution"
        case .withdrawal: return "Investment withdrawal"
        case .transfer: return t.type == .valuation ? "Investment value update" : t.type.displayName
        }
    }

    private func journal(_ entries: [JournalEntry]) -> some View {
        Section {
            ForEach(entries) { entry in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("#\(entry.entryNo)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        Text(entry.kind == .reversal ? "Reversal" : "Entry").font(.subheadline.weight(.semibold))
                            .foregroundStyle(entry.kind == .reversal ? Theme.expense : .primary)
                        Spacer()
                        Text(entry.entryDate.date().formatted(date: .abbreviated, time: .omitted))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(entry.lines, id: \.lineNo) { line in
                        HStack {
                            Text(line.ledgerAccountName).font(.caption)
                            Spacer()
                            Text(line.amount >= 0 ? "Dr" : "Cr").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
                            Text(MoneyFormatter.format(abs(line.amount), currency: line.currency, showCurrency: false))
                                .font(.caption.monospacedDigit())
                        }
                    }
                }
                .padding(.vertical, 4)
            }
        } header: {
            Text("Ledger history")
        } footer: {
            Text("Every entry balances: debits equal credits.")
        }
    }
}
