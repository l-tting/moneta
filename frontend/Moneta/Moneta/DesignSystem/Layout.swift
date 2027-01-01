import SwiftUI

/// One spacing scale for every screen.
enum Spacing {
    static let xs: CGFloat = 4
    static let s: CGFloat = 8
    static let m: CGFloat = 12
    static let l: CGFloat = 16
    static let xl: CGFloat = 24
    /// Between sections of a screen.
    static let section: CGFloat = 32
    /// Left/right margin of every primary screen.
    static let screen: CGFloat = 20
    /// Minimum height of list rows (transactions, accounts, investments).
    static let row: CGFloat = 60
}

/// Animation timing shared across screens. Subtle and fast; views that move
/// content check Reduce Motion and fall back to fades.
enum Motion {
    /// Focus rings, toggles, small state changes.
    static let quick = Animation.easeOut(duration: 0.18)
    /// Validation messages, button states, mode changes.
    static let standard = Animation.snappy(duration: 0.28)
    /// Whole-screen transitions (auth → app).
    static let screen = Animation.easeOut(duration: 0.35)
    /// Delay between staggered elements appearing.
    static let stagger: Double = 0.05
}

/// Radii used throughout.
enum Radius {
    static let card: CGFloat = 18
    static let control: CGFloat = 14
}

/// The header of a primary screen: title (and optional subtitle). Home also
/// shows its two actions at the top right, side by side: notifications, then
/// the profile avatar. A stack showing actions must handle `ProfileRoute`.
struct PrimaryHeader: View {
    let title: String
    var subtitle: String?
    var showsActions = false
    @Environment(AppData.self) private var data
    @Environment(SessionStore.self) private var session
    @State private var showNotifications = false

    var body: some View {
        HStack(alignment: .top, spacing: Spacing.m) {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text(title)
                    .font(Typography.screenTitle)
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .accessibilityAddTraits(.isHeader)
                if let subtitle {
                    Text(subtitle).font(.subheadline).foregroundStyle(Theme.textSecondary)
                }
            }
            Spacer(minLength: Spacing.m)
            if showsActions { actions.padding(.top, 3) }
        }
        .padding(.top, Spacing.s)
    }

    private var actions: some View {
        HStack(spacing: Spacing.m) {
            Button { showNotifications = true } label: {
                Image(systemName: "bell")
                    .font(.system(size: 19, weight: .regular))
                    .foregroundStyle(Theme.textPrimary)
                    .frame(width: 36, height: 36)
                    .overlay(alignment: .topTrailing) {
                        if data.inbox.unreadCount > 0 {
                            Circle().fill(Theme.accent).frame(width: 8, height: 8)
                                .overlay(Circle().strokeBorder(Theme.background, lineWidth: 1.5))
                                .offset(x: -7, y: 7)
                                .accessibilityHidden(true)
                        }
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Notifications")
            .accessibilityValue(data.inbox.unreadCount > 0 ? "\(data.inbox.unreadCount) unread" : "No unread")

            NavigationLink(value: ProfileRoute()) {
                ProfileAvatar(name: session.user?.displayName, email: session.user?.email, size: 34)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Profile")
            .accessibilityValue(profileInitial(name: session.user?.displayName, email: session.user?.email) ?? "")
        }
        .sheet(isPresented: $showNotifications) {
            NotificationsPanel().presentationDragIndicator(.visible)
        }
        .task { await data.inbox.refresh() }
    }
}

/// A circle with the user's first initial (person glyph when there is none).
struct ProfileAvatar: View {
    let name: String?
    let email: String?
    var size: CGFloat = 34

    var body: some View {
        Group {
            if let initial = profileInitial(name: name, email: email) {
                Text(initial)
                    .font(.system(size: size * 0.45, weight: .semibold, design: .rounded))
            } else {
                Image(systemName: "person.fill").font(.system(size: size * 0.42))
            }
        }
        .foregroundStyle(Theme.accent)
        .frame(width: size, height: size)
        .background(Theme.accentSoft, in: Circle())
        .accessibilityHidden(true)
    }
}

/// A section title with an optional trailing action ("See all", "Add").
struct SectionHeader: View {
    let title: String
    var actionTitle: String?
    var action: (() -> Void)?

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(Typography.sectionTitle).accessibilityAddTraits(.isHeader)
            Spacer()
            if let actionTitle, let action {
                Button(actionTitle, action: action).font(.subheadline.weight(.medium))
                    .accessibilityIdentifier("section.\(title)")
            }
        }
        .padding(.horizontal, Spacing.xs)
    }
}

/// Rows on one surface, separated by inset dividers. Use instead of a card
/// per row.
struct RowGroup<Data: RandomAccessCollection, Row: View>: View where Data.Element: Identifiable {
    let items: Data
    var dividerInset: CGFloat = 64
    @ViewBuilder let row: (Data.Element) -> Row

    var body: some View {
        VStack(spacing: 0) {
            ForEach(items) { item in
                row(item)
                if item.id != items.last?.id { Divider().padding(.leading, dividerInset) }
            }
        }
        .padding(.vertical, Spacing.xs)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
    }
}

/// The standard primary-screen container: header, then sections with
/// generous spacing, scrolling vertically.
struct PrimaryScroll<Content: View>: View {
    let title: String
    var subtitle: String?
    var showsActions = false
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.section) {
                PrimaryHeader(title: title, subtitle: subtitle, showsActions: showsActions)
                content
            }
            .padding(.horizontal, Spacing.screen)
            .padding(.bottom, Spacing.section)
        }
        .background(Theme.background)
        .toolbar(.hidden, for: .navigationBar)
        .statusBarBackdrop()
    }
}

extension View {
    /// Content scrolled under the status bar is covered by a bar material,
    /// so it never collides with the clock and indicators.
    func statusBarBackdrop() -> some View {
        safeAreaInset(edge: .top, spacing: 0) {
            Color.clear.frame(height: 0).background(.bar)
        }
    }
}

/// Money in, money out and net for a month: two figures side by side, then
/// the net. Used by Home and Cashflow so both read the same way. Figures come
/// straight from the dashboard API (transfers and opening balances excluded).
struct MonthSummaryCard: View {
    let income: Int64
    let expenses: Int64
    let net: Int64
    let currency: String
    var footnote: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.l) {
            HStack(alignment: .top, spacing: Spacing.m) {
                figure("Money in", "arrow.down.left", income, Theme.income)
                Rectangle().fill(Theme.separator.opacity(0.5)).frame(width: 1)
                figure("Money out", "arrow.up.right", expenses, Theme.expense)
            }
            .fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                Text("Net").font(.subheadline.weight(.semibold))
                Spacer()
                AmountText(minor: net, currency: currency, font: .amount(17, weight: .bold), colored: true, showPlus: true)
            }
            .accessibilityElement(children: .combine)
            if let footnote {
                Text(footnote).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(Spacing.l)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
    }

    private func figure(_ title: String, _ symbol: String, _ amount: Int64, _ tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label {
                Text(title)
            } icon: {
                Image(systemName: symbol).font(.caption2.weight(.bold)).foregroundStyle(tint)
            }
            .font(Typography.label)
            .foregroundStyle(.secondary)
            AmountText(minor: amount, currency: currency, font: Typography.figureAmount)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// "This month" / "March 2027" with previous/next month buttons.
struct MonthHeader: View {
    let title: String
    let canGoForward: Bool
    let onShift: (Int) -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(Typography.sectionTitle).accessibilityAddTraits(.isHeader)
                .contentTransition(.opacity)
            Spacer()
            HStack(spacing: Spacing.s) {
                monthButton("chevron.left", "Previous month", enabled: true) { onShift(-1) }
                monthButton("chevron.right", "Next month", enabled: canGoForward) { onShift(1) }
            }
        }
        .padding(.horizontal, Spacing.xs)
    }

    private func monthButton(_ symbol: String, _ label: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.subheadline.weight(.semibold))
                .frame(width: 32, height: 32)
                .background(Theme.fill, in: Circle())
        }
        .buttonStyle(.pressable)
        .foregroundStyle(enabled ? Theme.accent : Theme.textTertiary)
        .disabled(!enabled)
        .accessibilityLabel(label)
    }
}
