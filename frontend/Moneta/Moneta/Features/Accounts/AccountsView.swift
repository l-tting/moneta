import SwiftUI

/// Navigation value for the Accounts management screen (pushed from Home).
struct AccountsRoute: Hashable {}

/// Accounts: where everyday money is held (M-Pesa, bank, cash), grouped by
/// type. Investments live on Wealth, never here. Pushed onto Home's stack
/// (Home → My Accounts → See all); account rows push `UUID` values, which the
/// hosting stack maps to `AccountDetailView`.
struct AccountsScreen: View {
    @Environment(AppData.self) private var data
    @State private var showArchived = false
    @State private var showCreate = false

    private var active: [Account] { data.accounts.filter { $0.status == .active } }
    private var archived: [Account] { data.accounts.filter { $0.status == .archived } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.section) {
                Button { showCreate = true } label: { Label("Add account", systemImage: "plus") }
                    .buttonStyle(.primary)

                if let error = data.loadError {
                    ErrorBanner(message: error) { Task { await data.load() } }
                }
                if !data.isLoaded {
                    Card { ForEach(0..<3, id: \.self) { _ in SkeletonRow() } }
                } else if active.isEmpty {
                    EmptyStateView(style: .featured, symbol: "wallet.pass", title: "No accounts yet",
                                   message: "Add your M-Pesa, bank and cash accounts to start tracking.")
                } else {
                    ForEach(AccountKind.allCases) { kind in
                        let group = active.filter { $0.kind == kind }
                        if !group.isEmpty {
                            VStack(alignment: .leading, spacing: Spacing.m) {
                                SectionHeader(title: kind.groupTitle)
                                accountRows(group)
                            }
                        }
                    }
                }

                if !archived.isEmpty {
                    VStack(alignment: .leading, spacing: Spacing.m) {
                        Button {
                            withAnimation(.snappy(duration: 0.25)) { showArchived.toggle() }
                        } label: {
                            HStack {
                                Text("Archived (\(archived.count))").font(.subheadline.weight(.medium))
                                Image(systemName: "chevron.down")
                                    .font(.caption.weight(.semibold))
                                    .rotationEffect(.degrees(showArchived ? 180 : 0))
                                Spacer()
                            }
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, Spacing.xs)
                        }
                        .buttonStyle(.plain)
                        if showArchived { accountRows(archived) }
                    }
                }
            }
            .padding(.horizontal, Spacing.screen)
            .padding(.top, Spacing.s)
            .padding(.bottom, Spacing.section)
        }
        .background(Theme.background)
        .refreshable { await data.load() }
        .navigationTitle("Accounts")
        .navigationBarTitleDisplayMode(.large)
        .sheet(isPresented: $showCreate) { AddAccountView() }
    }

    private func accountRows(_ accounts: [Account]) -> some View {
        RowGroup(items: accounts, dividerInset: 68) { account in
            NavigationLink(value: account.id) {
                AccountRow(account: account)
                    .padding(.horizontal, Spacing.l)
                    .frame(minHeight: Spacing.row)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
        }
    }
}

extension AccountKind {
    /// Heading for a group of accounts of this kind.
    var groupTitle: String {
        switch self {
        case .mpesa: return "M-Pesa"
        case .bank: return "Bank accounts"
        case .cash: return "Cash"
        }
    }
}

struct AccountRow: View {
    let account: Account

    var body: some View {
        HStack(spacing: Spacing.m) {
            IconBadge(symbol: account.kind.symbol, size: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(account.name).font(.body.weight(.medium)).foregroundStyle(.primary).lineLimit(1)
                Text([account.kind.displayName, account.institution, account.currency].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: Spacing.s)
            AmountText(minor: account.balance, currency: account.currency, font: .amount(16, weight: .semibold))
            Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
        }
        .opacity(account.status == .archived ? 0.6 : 1)
        .accessibilityElement(children: .combine)
    }
}

struct AccountDetailView: View {
    let accountID: UUID
    @Environment(AppData.self) private var data
    @State private var account: Account?
    @State private var showEdit = false
    @State private var errorMessage: String?
    @State private var working = false
    @State private var confirmArchive = false

    var body: some View {
        VStack(spacing: 0) {
            if let account {
                VStack(spacing: Spacing.s) {
                    IconBadge(symbol: account.kind.symbol, size: 48)
                    VStack(spacing: 2) {
                        Text(account.name).font(.title3.weight(.semibold))
                        Text([account.kind.displayName, account.institution].compactMap { $0 }.joined(separator: " · "))
                            .font(Typography.caption).foregroundStyle(.secondary)
                    }
                    AmountText(minor: account.balance, currency: account.currency, font: Typography.heroAmount)
                        .accessibilityLabel("Balance \(MoneyFormatter.format(account.balance, currency: account.currency))")
                    if account.status == .archived {
                        Label("Archived", systemImage: "archivebox").font(.caption).foregroundStyle(.secondary)
                    }
                    if let errorMessage { ErrorBanner(message: errorMessage).padding(.top, 4) }
                }
                .padding(.vertical, Spacing.xl)
                .padding(.horizontal, Spacing.l)
                .frame(maxWidth: .infinity)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
                .padding(.horizontal, Spacing.l)
                .padding(.top, Spacing.s)
                .frame(maxWidth: .infinity)
                .background(Theme.background)
            }
            ActivityView(fixedFilter: TransactionFilter(accountId: accountID))
        }
        .navigationTitle(account?.name ?? "Account")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: Transaction.self) { TransactionDetailView(transactionID: $0.id) }
        .toolbar {
            if let account {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button { showEdit = true } label: { Label("Edit", systemImage: "pencil") }
                        if account.status == .active {
                            Button(role: .destructive) { confirmArchive = true } label: { Label("Archive", systemImage: "archivebox") }
                        } else {
                            Button { Task { await setArchived(false) } } label: { Label("Unarchive", systemImage: "tray.and.arrow.up") }
                        }
                    } label: {
                        if working { ProgressView() } else { Image(systemName: "ellipsis.circle") }
                    }
                    .accessibilityLabel("Account actions")
                }
            }
        }
        .sheet(isPresented: $showEdit) { if let account { AccountFormView(account: account) } }
        .confirmationDialog("Archive this account?", isPresented: $confirmArchive, titleVisibility: .visible) {
            Button("Archive", role: .destructive) { Task { await setArchived(true) } }
        } message: {
            Text("Only accounts with a zero balance can be archived. History is kept.")
        }
        .task(id: data.revision) { await load() }
    }

    private func load() async {
        do {
            account = try await data.api.account(accountID)
        } catch {
            errorMessage = error.userMessage
        }
    }

    private func setArchived(_ archived: Bool) async {
        guard let account else { return }
        working = true
        defer { working = false }
        do {
            self.account = archived
                ? try await data.api.archiveAccount(account.id, version: account.version)
                : try await data.api.unarchiveAccount(account.id, version: account.version)
            errorMessage = nil
            Haptics.success()
            await data.didChange()
        } catch {
            errorMessage = error.userMessage
            Haptics.error()
        }
    }
}

/// Edits an existing account's name and institution. New accounts are added
/// with AddAccountView.
@MainActor
@Observable
final class AccountFormViewModel {
    let existing: Account
    var name: String
    var institution: String
    var isSubmitting = false
    var errorMessage: String?
    var fieldErrors: [String: String] = [:]

    init(account: Account) {
        existing = account
        name = account.name
        institution = account.institution ?? ""
    }

    func submit(api: MonetaAPI) async -> Account? {
        fieldErrors = [:]
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedInstitution = institution.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedName.isEmpty || trimmedName.count > 100 { fieldErrors["name"] = "Enter a name (up to 100 characters)." }
        if trimmedInstitution.count > 100 { fieldErrors["institution"] = "Use at most 100 characters." }
        guard fieldErrors.isEmpty, !isSubmitting else { return nil }
        isSubmitting = true
        defer { isSubmitting = false }
        do {
            let result = try await api.updateAccount(existing.id, UpdateAccountRequest(
                name: trimmedName, institution: trimmedInstitution.isEmpty ? nil : trimmedInstitution,
                version: existing.version))
            Haptics.success()
            return result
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

struct AccountFormView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppData.self) private var data
    @State private var model: AccountFormViewModel

    init(account: Account) {
        _model = State(initialValue: AccountFormViewModel(account: account))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Account name", text: $model.name)
                    error("name")
                    LabeledContent("Type", value: model.existing.kind.displayName)
                    TextField("Provider (optional), e.g. Safaricom", text: $model.institution)
                    error("institution")
                }
                if let message = model.errorMessage {
                    Section { ErrorBanner(message: message) }
                        .listRowBackground(Color.clear).listRowInsets(EdgeInsets())
                }
            }
            .navigationTitle("Edit account")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if model.isSubmitting { ProgressView() } else {
                        Button("Save") {
                            Task {
                                if await model.submit(api: data.api) != nil {
                                    await data.didChange()
                                    dismiss()
                                }
                            }
                        }
                        .fontWeight(.semibold)
                    }
                }
            }
            .interactiveDismissDisabled(model.isSubmitting)
        }
    }

    @ViewBuilder
    private func error(_ key: String) -> some View {
        if let message = model.fieldErrors[key] {
            Text(message).font(.caption).foregroundStyle(Theme.expense)
        }
    }
}
