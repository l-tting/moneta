import SwiftUI

// Friendly "add an account" flow. It sends the same CreateAccountRequest as
// before (POST /api/v1/accounts); only the presentation is simplified. A
// non-zero balance is still recorded by the backend as an opening balance,
// never as income.

extension AccountKind {
    /// Plain-language description shown on the type choice cards.
    var tagline: String {
        switch self {
        case .mpesa: return "Mobile money"
        case .bank: return "Bank account"
        case .cash: return "Physical money"
        }
    }

    /// Name pre-filled when this type is chosen. Empty means "ask the user"
    /// (for a bank, the bank's name).
    var suggestedName: String {
        switch self {
        case .mpesa: return "M-Pesa"
        case .bank: return ""
        case .cash: return "Cash Wallet"
        }
    }
}

@MainActor
@Observable
final class AddAccountViewModel {
    enum Field: String { case kind, name, balance }

    private(set) var kind: AccountKind?
    var name = ""
    var balanceText = ""
    var isSubmitting = false
    var errorMessage: String?
    var fieldErrors: [Field: String] = [:]
    private var keys = IdempotencyKeys<CreateAccountRequest>()

    static let maxNameLength = 100

    var nameLabel: String { kind == .bank ? "Bank name" : "Account name" }
    var namePlaceholder: String {
        switch kind {
        case .bank: return "e.g. Equity Bank"
        case .cash: return "e.g. Cash Wallet"
        default: return "e.g. M-Pesa"
        }
    }

    /// Picks a type and suggests a name, but never overwrites a name the user
    /// typed themselves: the suggestion is applied only while the field is
    /// empty or still holds another type's untouched suggestion.
    func select(_ newKind: AccountKind) {
        let current = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let untouched = current.isEmpty || AccountKind.allCases.contains { $0.suggestedName == current }
        kind = newKind
        if untouched { name = newKind.suggestedName }
        fieldErrors[.kind] = nil
        if untouched { fieldErrors[.name] = nil }
        errorMessage = nil
    }

    /// Validates the form and builds the request, or records field errors.
    /// An empty balance means zero.
    func makeRequest(today: Date = Date()) -> CreateAccountRequest? {
        fieldErrors = [:]
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if kind == nil { fieldErrors[.kind] = "Choose where you keep this money." }
        if trimmedName.isEmpty {
            fieldErrors[.name] = kind == .bank ? "Enter your bank's name." : "Give this account a name."
        } else if trimmedName.count > Self.maxNameLength {
            fieldErrors[.name] = "Use at most \(Self.maxNameLength) characters."
        }
        var balance: Int64 = 0
        if !balanceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            do { balance = try MoneyFormatter.parse(balanceText) } catch {
                fieldErrors[.balance] = Self.balanceMessage(for: error)
            }
        }
        guard fieldErrors.isEmpty, let kind else { return nil }
        var request = CreateAccountRequest(name: trimmedName, kind: kind)
        request.openingBalance = balance
        if balance > 0 { request.openingDate = LocalDate(date: today) }
        return request
    }

    static func balanceMessage(for error: Error) -> String {
        switch error as? MoneyParseError {
        case .negative: return "The balance can't be negative."
        case .tooManyDecimals: return "Use at most 2 decimal places."
        case .tooLarge: return "That amount is too large."
        default: return "Enter an amount like 1,500 or 1500.50."
        }
    }

    func submit(api: MonetaAPI) async -> Account? {
        guard !isSubmitting else { return nil }
        errorMessage = nil
        guard let request = makeRequest() else {
            Haptics.error()
            return nil
        }
        isSubmitting = true
        defer { isSubmitting = false }
        do {
            let account = try await api.createAccount(request, idempotencyKey: keys.key(for: request))
            Haptics.success()
            return account
        } catch {
            if case let .server(_, _, _, _, details)? = error as? APIError {
                for d in details {
                    switch d.field {
                    case "name": fieldErrors[.name] = d.message
                    case "kind": fieldErrors[.kind] = d.message
                    case "opening_balance", "opening_date": fieldErrors[.balance] = d.message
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

struct AddAccountView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppData.self) private var data
    @Environment(SessionStore.self) private var session
    @State private var model = AddAccountViewModel()
    @FocusState private var focused: AddAccountViewModel.Field?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Where do you keep your money?")
                            .font(.system(.title, design: .rounded).weight(.bold))
                        Text("Add an account to start tracking your money.")
                            .foregroundStyle(.secondary)
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(AccountKind.allCases) { kind in
                            AccountKindOption(kind: kind, isSelected: model.kind == kind) {
                                withAnimation(.snappy(duration: 0.2)) { model.select(kind) }
                                focused = kind == .bank ? .name : nil
                            }
                        }
                        fieldError(.kind)
                    }

                    VStack(alignment: .leading, spacing: 18) {
                        labeled(model.nameLabel, field: .name) {
                            TextField(model.namePlaceholder, text: $model.name)
                                .textInputAutocapitalization(.words)
                                .autocorrectionDisabled()
                                .submitLabel(.next)
                                .focused($focused, equals: .name)
                                .onSubmit { focused = nil }
                        }
                        labeled("Current balance", field: .balance, boxed: false,
                                hint: "How much is in this account right now. Leave empty for zero.") {
                            MoneyInput(label: "Current balance", text: $model.balanceText, currency: session.baseCurrency,
                                       style: .field, isInvalid: model.fieldErrors[.balance] != nil)
                        }
                    }

                    if let message = model.errorMessage {
                        ErrorBanner(message: message)
                    }

                    Button {
                        focused = nil
                        Task { await save() }
                    } label: {
                        if model.isSubmitting {
                            HStack(spacing: 10) {
                                ProgressView().tint(.white)
                                Text("Adding…")
                            }
                        } else {
                            Text("Add account")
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
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(model.isSubmitting)
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { focused = nil; hideKeyboard() }
                }
            }
            .interactiveDismissDisabled(model.isSubmitting)
        }
    }

    private func save() async {
        if await model.submit(api: data.api) != nil {
            await data.didChange()
            dismiss()
        }
    }

    @ViewBuilder
    private func fieldError(_ field: AddAccountViewModel.Field) -> some View {
        if let message = model.fieldErrors[field] {
            Label(message, systemImage: "exclamationmark.circle")
                .font(.caption)
                .foregroundStyle(Theme.expense)
        }
    }

    private func labeled<Content: View>(_ title: String, field: AddAccountViewModel.Field, boxed: Bool = true, hint: String? = nil,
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
            if hasError {
                fieldError(field)
            } else if let hint {
                Text(hint).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// One tappable account type card. The whole card is the hit target.
struct AccountKindOption: View {
    let kind: AccountKind
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                IconBadge(symbol: kind.symbol, tint: isSelected ? Theme.accent : .secondary, size: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(kind.displayName).font(.headline).foregroundStyle(.primary)
                    Text(kind.tagline).font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title2)
                    .foregroundStyle(isSelected ? Theme.accent : Theme.textTertiary)
                    .accessibilityHidden(true)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isSelected ? Theme.accent.opacity(0.10) : Theme.surface,
                        in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                .strokeBorder(isSelected ? Theme.accent : .clear, lineWidth: 2))
            .contentShape(RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(kind.displayName), \(kind.tagline)")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .sensoryFeedback(.selection, trigger: isSelected)
    }
}

#Preview {
    AddAccountView()
        .environment(AppData(api: MonetaAPI(client: APIClient(tokenStore: InMemoryTokenStore()))))
}
