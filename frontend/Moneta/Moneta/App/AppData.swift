import Observation
import SwiftUI

/// Shared reference data (accounts and categories) for pickers and name
/// lookups, plus a `revision` counter that screens observe to reload after any
/// financial change. Always loaded from the API; nothing is cached on disk (D28).
@MainActor
@Observable
final class AppData {
    private(set) var accounts: [Account] = []
    private(set) var categories: [Category] = []
    /// All investments (any status), for names and pickers. Values shown on
    /// investment screens are loaded fresh from the API.
    private(set) var investments: [Investment] = []
    private(set) var isLoaded = false
    var loadError: String?
    /// Incremented after any write so dashboard/history/accounts reload.
    private(set) var revision = 0

    let api: MonetaAPI
    /// Local payment reminders for recurring expenses (D39).
    let reminders: ReminderScheduler
    /// Delivered notifications for the in-app panel.
    let inbox: NotificationInbox

    init(api: MonetaAPI, reminders: ReminderScheduler? = nil, inbox: NotificationInbox? = nil) {
        self.api = api
        let center = SystemNotificationCenter()
        self.reminders = reminders ?? ReminderScheduler(center: center)
        self.inbox = inbox ?? NotificationInbox(center: center)
    }

    var activeAccounts: [Account] { accounts.filter { $0.status == .active } }

    func activeCategories(_ kind: CategoryKind) -> [Category] {
        categories.filter { $0.kind == kind && $0.status == .active }
    }

    func account(_ id: UUID?) -> Account? { id.flatMap { id in accounts.first { $0.id == id } } }
    func investment(_ id: UUID?) -> Investment? { id.flatMap { id in investments.first { $0.id == id } } }
    var activeInvestments: [Investment] { investments.filter { $0.status == .active } }
    /// Name of an everyday account or an investment.
    func accountName(_ id: UUID?) -> String? { account(id)?.name ?? investment(id)?.name }

    /// What a transfer means to the user: a plain transfer, or money moving
    /// into (contribution) or out of (withdrawal) an investment.
    enum TransferKind { case transfer, contribution, withdrawal }
    func transferKind(_ t: Transaction) -> TransferKind {
        guard t.type == .transfer else { return .transfer }
        if investment(t.toAccountId) != nil { return .contribution }
        if investment(t.fromAccountId) != nil { return .withdrawal }
        return .transfer
    }
    /// True when the transaction touches an investment (shown on investment screens).
    func involvesInvestment(_ t: Transaction) -> Bool {
        t.type == .valuation || transferKind(t) != .transfer || investment(t.accountId) != nil
    }
    func category(_ id: UUID?) -> Category? { id.flatMap { id in categories.first { $0.id == id } } }

    func load() async {
        do {
            async let a = api.accounts(status: "all")
            async let c = api.categories(status: "all")
            async let i = api.investments(status: "all")
            (accounts, categories, investments) = try await (a, c, i.investments)
            isLoaded = true
            loadError = nil
        } catch {
            loadError = error.userMessage
        }
    }

    /// Call after a successful write.
    func didChange() async {
        revision += 1
        await load()
        // Any write may change what's due (paid, edited, paused, removed).
        await reminders.reconcile(api: api)
    }

    func reset() {
        accounts = []
        categories = []
        investments = []
        isLoaded = false
        revision += 1
        Task { await reminders.removeAll() }
        inbox.reset()
    }

    /// Short title for a transaction row.
    func title(for t: Transaction) -> String {
        if !t.description.isEmpty { return t.description }
        if let payee = t.payee, !payee.isEmpty { return payee }
        switch t.type {
        case .income, .expense:
            return category(t.categoryId)?.name ?? t.type.displayName
        case .transfer:
            let from = accountName(t.fromAccountId) ?? "Account"
            let to = accountName(t.toAccountId) ?? "Account"
            return "\(from) → \(to)"
        case .openingBalance:
            return investment(t.accountId) != nil ? "Initial contribution" : "Opening balance"
        case .valuation:
            return "Value update"
        }
    }

    func subtitle(for t: Transaction) -> String {
        switch t.type {
        case .income, .expense:
            let cat = category(t.categoryId)?.name
            let acc = account(t.accountId)?.name
            return [cat, acc].compactMap { $0 }.joined(separator: " · ")
        case .transfer:
            switch transferKind(t) {
            case .contribution: return "Investment contribution"
            case .withdrawal: return "Investment withdrawal"
            case .transfer: return "Transfer"
            }
        case .openingBalance:
            return accountName(t.accountId) ?? ""
        case .valuation:
            let name = accountName(t.accountId)
            return [t.amount >= 0 ? "Gain" : "Loss", name].compactMap { $0 }.joined(separator: " · ")
        }
    }

    func symbol(for t: Transaction) -> String {
        if (t.type == .income || t.type == .expense), let icon = category(t.categoryId)?.icon, !icon.isEmpty {
            return icon
        }
        if t.type == .transfer && transferKind(t) != .transfer { return "chart.line.uptrend.xyaxis" }
        return Theme.symbol(for: t.type)
    }

    func tint(for t: Transaction) -> Color {
        if t.type == .transfer && transferKind(t) != .transfer { return Theme.investment }
        return Theme.color(for: t.type)
    }
}
