import SwiftUI

@MainActor
@Observable
final class AddInvestmentViewModel {
    enum Field: Hashable { case kind, name, institution, contribution, funding, value, date }
    /// Where the initial contribution came from.
    enum Source: Hashable { case alreadyInvested, fromAccount }

    var kind: InvestmentKind?
    var name = ""
    var institution = ""
    var contributionText = ""
    var source: Source = .alreadyInvested
    var fundingAccountId: UUID?
    var currentValueText = ""
    var date = Date()
    var isSubmitting = false
    var errorMessage: String?
    var fieldErrors: [Field: String] = [:]
    private var keys = IdempotencyKeys<CreateInvestmentRequest>()

    var namePlaceholder: String {
        switch kind {
        case .mmf: return "e.g. CIC Money Market Fund"
        case .treasuryBill: return "e.g. 91-day T-Bill"
        case .treasuryBond: return "e.g. IFB1/2023/17"
        case .stock: return "e.g. Safaricom shares"
        case .etf: return "e.g. S&P 500 ETF"
        case .otherInvestment, .none: return "e.g. SACCO shares"
        }
    }

    /// Validates and builds the request. Empty amounts mean zero / "same as
    /// invested"; money never passes through floating point.
    func makeRequest(today: LocalDate = .today()) -> CreateInvestmentRequest? {
        fieldErrors = [:]
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedInstitution = institution.trimmingCharacters(in: .whitespacesAndNewlines)
        if kind == nil { fieldErrors[.kind] = "Choose the type of investment." }
        if trimmedName.isEmpty { fieldErrors[.name] = "Give this investment a name." }
        else if trimmedName.count > 100 { fieldErrors[.name] = "Use at most 100 characters." }
        if trimmedInstitution.count > 100 { fieldErrors[.institution] = "Use at most 100 characters." }

        var contribution: Int64 = 0
        if !contributionText.trimmingCharacters(in: .whitespaces).isEmpty {
            do { contribution = try MoneyFormatter.parse(contributionText) } catch {
                fieldErrors[.contribution] = AddAccountViewModel.balanceMessage(for: error)
            }
        }
        var value: Int64?
        if !currentValueText.trimmingCharacters(in: .whitespaces).isEmpty {
            do { value = try MoneyFormatter.parse(currentValueText) } catch {
                fieldErrors[.value] = AddAccountViewModel.balanceMessage(for: error)
            }
        }
        if fieldErrors[.contribution] == nil && fieldErrors[.value] == nil {
            if source == .fromAccount && contribution > 0 && fundingAccountId == nil {
                fieldErrors[.funding] = "Choose the account the money came from."
            }
            if contribution == 0, let value, value > 0 {
                fieldErrors[.contribution] = "Enter how much you put in, so gains can be worked out."
            }
        }
        if today < LocalDate(date: date) { fieldErrors[.date] = "The date can't be in the future." }
        guard fieldErrors.isEmpty, let kind else { return nil }

        var r = CreateInvestmentRequest(name: trimmedName, kind: kind)
        r.institution = trimmedInstitution.isEmpty ? nil : trimmedInstitution
        r.initialContribution = contribution
        r.currentValue = value
        r.investmentDate = LocalDate(date: date)
        if source == .fromAccount && contribution > 0 { r.fundingAccountId = fundingAccountId }
        return r
    }

    func submit(api: MonetaAPI) async -> Investment? {
        guard !isSubmitting else { return nil }
        errorMessage = nil
        guard let request = makeRequest() else {
            Haptics.error()
            return nil
        }
        isSubmitting = true
        defer { isSubmitting = false }
        do {
            let inv = try await api.createInvestment(request, idempotencyKey: keys.key(for: request))
            Haptics.success()
            return inv
        } catch {
            if case let .server(_, _, _, _, details)? = error as? APIError {
                for d in details {
                    switch d.field {
                    case "name": fieldErrors[.name] = d.message
                    case "kind": fieldErrors[.kind] = d.message
                    case "institution": fieldErrors[.institution] = d.message
                    case "initial_contribution": fieldErrors[.contribution] = d.message
                    case "current_value": fieldErrors[.value] = d.message
                    case "funding_account_id": fieldErrors[.funding] = d.message
                    case "investment_date": fieldErrors[.date] = d.message
                    default: break
                    }
                }
            }
            errorMessage = error.userMessage
            Haptics.error()
            return nil
        }
    }
}

struct AddInvestmentView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppData.self) private var data
    @Environment(SessionStore.self) private var session
    @State private var model = AddInvestmentViewModel()
    @FocusState private var focused: AddInvestmentViewModel.Field?

    private let columns = [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Add an investment")
                            .font(.system(.title, design: .rounded).weight(.bold))
                        Text("Record what you put in and what it's worth now. It counts towards your net worth, not your spending money.")
                            .foregroundStyle(.secondary)
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        LazyVGrid(columns: columns, spacing: 10) {
                            ForEach(InvestmentKind.allCases) { kind in
                                InvestmentKindTile(kind: kind, isSelected: model.kind == kind) {
                                    withAnimation(.snappy(duration: 0.2)) {
                                        model.kind = kind
                                        model.fieldErrors[.kind] = nil
                                    }
                                }
                            }
                        }
                        fieldError(.kind)
                    }

                    VStack(alignment: .leading, spacing: 18) {
                        labeled("Name", field: .name) {
                            TextField(model.namePlaceholder, text: $model.name)
                                .textInputAutocapitalization(.words)
                                .focused($focused, equals: .name)
                                .submitLabel(.next)
                                .onSubmit { focused = .institution }
                        }
                        labeled("Provider (optional)", field: .institution) {
                            TextField("e.g. CIC Asset Management", text: $model.institution)
                                .textInputAutocapitalization(.words)
                                .focused($focused, equals: .institution)
                                .submitLabel(.next)
                                .onSubmit { focused = nil }
                        }
                        labeled("Amount invested", field: .contribution, boxed: false,
                                hint: "What you've put in so far. Leave empty to add money later.") {
                            MoneyInput(label: "Amount invested", text: $model.contributionText, currency: session.baseCurrency,
                                       style: .field, isInvalid: model.fieldErrors[.contribution] != nil)
                        }
                        source
                        labeled("Current value (optional)", field: .value, boxed: false,
                                hint: "From your latest statement. Leave empty if it's the same as what you invested.") {
                            MoneyInput(label: "Current value", text: $model.currentValueText, currency: session.baseCurrency,
                                       style: .field, placeholder: "Same as invested",
                                       isInvalid: model.fieldErrors[.value] != nil)
                        }
                        labeled("Date", field: .date) {
                            DatePicker("Invested on", selection: $model.date, in: ...Date(), displayedComponents: .date)
                        }
                    }

                    if let message = model.errorMessage { ErrorBanner(message: message) }

                    Button {
                        focused = nil
                        Task { await save() }
                    } label: {
                        if model.isSubmitting {
                            HStack(spacing: 10) { ProgressView().tint(.white); Text("Adding…") }
                        } else {
                            Text("Add investment")
                        }
                    }
                    .buttonStyle(.primary)
                    .disabled(model.isSubmitting)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Theme.background)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(model.isSubmitting) }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { focused = nil; hideKeyboard() }
                }
            }
            .interactiveDismissDisabled(model.isSubmitting)
            .task { if !data.isLoaded { await data.load() } }
        }
    }

    @ViewBuilder
    private var source: some View {
        let amount = (try? MoneyFormatter.parse(model.contributionText)) ?? 0
        if amount > 0 {
            VStack(alignment: .leading, spacing: 8) {
                Text("Where did this money come from?").font(.subheadline.weight(.semibold))
                Picker("Source", selection: $model.source) {
                    Text("Already invested").tag(AddInvestmentViewModel.Source.alreadyInvested)
                    Text("From an account").tag(AddInvestmentViewModel.Source.fromAccount)
                }
                .pickerStyle(.segmented)
                if model.source == .fromAccount {
                    AccountMenuPicker(title: "Paid from", selection: $model.fundingAccountId)
                    fieldError(.funding)
                    Text("Moved from that account as a transfer. It isn't counted as spending.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Money you invested before using Moneta. No account balance changes.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func save() async {
        if await model.submit(api: data.api) != nil {
            await data.didChange()
            dismiss()
        }
    }

    @ViewBuilder
    private func fieldError(_ field: AddInvestmentViewModel.Field) -> some View {
        if let message = model.fieldErrors[field] {
            Label(message, systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(Theme.expense)
        }
    }

    private func labeled<Content: View>(_ title: String, field: AddInvestmentViewModel.Field, boxed: Bool = true, hint: String? = nil,
                                        @ViewBuilder content: () -> Content) -> some View {
        let hasError = model.fieldErrors[field] != nil
        return VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline.weight(.semibold))
            // Amount inputs (MoneyInput) draw their own field; others get the box.
            if boxed {
                content()
                    .padding(14)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                        .strokeBorder(hasError ? Theme.expense : .clear, lineWidth: 1))
            } else {
                content()
            }
            if hasError { fieldError(field) } else if let hint {
                Text(hint).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// One tappable investment type tile; the whole tile is the hit target.
struct InvestmentKindTile: View {
    let kind: InvestmentKind
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    IconBadge(symbol: kind.symbol, tint: isSelected ? Theme.investment : .secondary, size: 36)
                    Spacer()
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(isSelected ? Theme.investment : Theme.textTertiary)
                        .accessibilityHidden(true)
                }
                Text(kind.displayName).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                    .lineLimit(2).minimumScaleFactor(0.85)
                Text(kind.tagline).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 116, alignment: .topLeading)
            .background(isSelected ? Theme.investment.opacity(0.10) : Theme.surface,
                        in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                .strokeBorder(isSelected ? Theme.investment : .clear, lineWidth: 2))
            .contentShape(RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(kind.displayName), \(kind.tagline)")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .sensoryFeedback(.selection, trigger: isSelected)
    }
}

/// A menu of the user's active everyday accounts with balances, in a field box.
struct AccountMenuPicker: View {
    let title: String
    @Binding var selection: UUID?
    @Environment(AppData.self) private var data

    var body: some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            if data.activeAccounts.isEmpty {
                Text("Add an account first").foregroundStyle(.secondary)
            } else {
                Picker(title, selection: $selection) {
                    Text("Choose…").tag(UUID?.none)
                    ForEach(data.activeAccounts) { a in
                        Text("\(a.name) · \(MoneyFormatter.format(a.balance, currency: a.currency))").tag(UUID?.some(a.id))
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
    }
}
