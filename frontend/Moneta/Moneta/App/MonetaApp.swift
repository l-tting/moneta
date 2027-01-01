import SwiftUI

@main
struct MonetaApp: App {
    @State private var session: SessionStore
    @State private var data: AppData

    init() {
        #if DEBUG
        // UI tests only (`-MonetaIsolatedSession`): tokens live in memory and
        // notifications go nowhere, so throwaway test users never read or
        // overwrite the simulator's saved session or its scheduled reminders.
        // Compiled out of Release builds entirely.
        if ProcessInfo.processInfo.arguments.contains("-MonetaIsolatedSession") {
            let session = SessionStore(client: APIClient(tokenStore: InMemoryTokenStore()))
            let center = IsolatedNotificationCenter()
            _session = State(initialValue: session)
            _data = State(initialValue: AppData(api: session.api, reminders: ReminderScheduler(center: center),
                                                inbox: NotificationInbox(center: center, defaults: Self.isolatedDefaults())))
            return
        }
        #endif
        let client = APIClient(tokenStore: KeychainTokenStore())
        let session = SessionStore(client: client)
        _session = State(initialValue: session)
        _data = State(initialValue: AppData(api: session.api))
    }

    #if DEBUG
    /// A throwaway defaults suite so isolated runs never touch the inbox's
    /// read state in the standard defaults.
    private static func isolatedDefaults() -> UserDefaults {
        let name = "moneta.isolated-session"
        UserDefaults().removePersistentDomain(forName: name)
        return UserDefaults(suiteName: name)! // a constant, valid suite name
    }
    #endif

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(session)
                .environment(data)
                .tint(Theme.accent)
        }
    }
}

struct RootView: View {
    #if DEBUG
    private static var debugScheme: ColorScheme? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-MonetaAppearance"), i + 1 < args.count else { return nil }
        return args[i + 1] == "dark" ? .dark : (args[i + 1] == "light" ? .light : nil)
    }
    #endif
    @Environment(SessionStore.self) private var session
    @Environment(AppData.self) private var data
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            switch session.state {
            case .restoring:
                ProgressView().controlSize(.large)
            case .signedOut:
                AuthView()
                    .transition(.opacity)
            case .signedIn:
                MainTabView()
                    .transition(reduceMotion ? .opacity
                                : .opacity.combined(with: .scale(scale: 0.985, anchor: .center)))
            }
        }
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : Motion.screen, value: session.state)
        #if DEBUG
        // UI review aid: `-MonetaAppearance dark|light` forces this app's
        // appearance without changing the simulator's own setting.
        .preferredColorScheme(Self.debugScheme)
        #endif
        .task { await session.start() }
        .onChange(of: session.state) { _, state in
            if state == .signedOut { data.reset() }
        }
    }
}

struct MainTabView: View {
    @Environment(AppData.self) private var data
    @Environment(\.scenePhase) private var scenePhase
    @State private var tab = Tab.home

    /// Four primary destinations, in this order: Home → Cashflow → Activity
    /// → Wealth (D41). Accounts are managed from Home (My Accounts → See all).
    /// Notifications and profile open from Home's header only. Income and
    /// expenses are added from Home or Cashflow; transfers from Home. Each
    /// opens full screen on that tab's own navigation stack.
    enum Tab: Hashable { case home, cashflow, activity, wealth }

    var body: some View {
        TabView(selection: $tab) {
            DashboardView(onSeeAllActivity: { tab = .activity })
                .tabItem { Label("Home", systemImage: "house") }
                .tag(Tab.home)
            CashflowView(onOpenActivity: { tab = .activity })
                .tabItem { Label("Cashflow", systemImage: "arrow.up.arrow.down") }
                .tag(Tab.cashflow)
            ActivityView()
                .tabItem { Label("Activity", systemImage: "list.bullet") }
                .tag(Tab.activity)
            WealthView()
                .tabItem { Label("Wealth", systemImage: "chart.pie") }
                .tag(Tab.wealth)
        }
        .task {
            if !data.isLoaded { await data.load() }
            await data.reminders.reconcile(api: data.api)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task {
                    await data.reminders.reconcile(api: data.api)
                    await data.inbox.refresh()
                }
            }
        }
        #if DEBUG
        // UI review aid: `-MonetaOpenTab cashflow|activity|wealth`
        // (`-MonetaOpenComposer` is handled by Home).
        .task {
            let args = ProcessInfo.processInfo.arguments
            if let i = args.firstIndex(of: "-MonetaOpenTab"), i + 1 < args.count {
                switch args[i + 1] {
                case "cashflow": tab = .cashflow
                case "activity": tab = .activity
                case "wealth": tab = .wealth
                default: break
                }
            }
        }
        #endif
    }
}

/// The "+" menu used on Home and Activity.
struct AddTransactionMenu: View {
    let onAdd: (NewTransactionType) -> Void

    var body: some View {
        Menu {
            Button { onAdd(.income) } label: { Label("Add income", systemImage: "arrow.down.left") }
            Button { onAdd(.expense) } label: { Label("Add expense", systemImage: "arrow.up.right") }
            Button { onAdd(.transfer) } label: { Label("Transfer money", systemImage: "arrow.left.arrow.right") }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background(Theme.accent, in: Circle())
        }
        .accessibilityLabel("Add transaction")
    }
}
