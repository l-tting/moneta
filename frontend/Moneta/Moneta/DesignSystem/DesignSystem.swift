import SwiftUI
import UIKit

/// Moneta's colour system. Views use these semantic names, never raw hex
/// values or ad-hoc opacities, so screens share one palette and adapt to
/// light and dark mode. Restrained: neutral surfaces, one teal brand accent,
/// muted semantic colours for money and status.
enum Theme {
    // MARK: Brand
    /// Primary accent (AccentColor asset, teal): primary buttons, selected
    /// tabs and states, focus, links.
    static let accent = Color.accentColor
    /// Quiet accent fill for selected chips, avatars and highlights.
    static let accentSoft = Color.accentColor.opacity(0.14)

    // MARK: Surfaces
    /// Main screen background.
    static let background = Color(uiColor: .systemGroupedBackground)
    /// Cards and grouped rows.
    static let surface = Color(uiColor: .secondarySystemGroupedBackground)
    /// Input fields, chips and secondary buttons.
    static let fill = Color(uiColor: .tertiarySystemFill)
    /// Hairlines and subtle borders.
    static let separator = Color(uiColor: .separator)

    // MARK: Text
    static let textPrimary = Color.primary
    static let textSecondary = Color.secondary
    static let textTertiary = Color(uiColor: .tertiaryLabel)

    // MARK: Money (muted)
    static let income = Color(light: 0x2E8459, dark: 0x5DBE8C)
    static let expense = Color(light: 0xB4483F, dark: 0xE2796F)
    static let transfer = Color(light: 0x4A6B8E, dark: 0x8EAED0)
    /// Investments use the brand accent rather than a palette of their own.
    static let investment = Color.accentColor

    // MARK: Status
    static let pending = Color(light: 0xA8741D, dark: 0xE0AA4F)
    static let paid = income
    static let overdue = expense
    static let disabled = Color(uiColor: .systemGray4)

    // MARK: Legacy names
    static let secondaryText = textSecondary
    static let cornerRadius: CGFloat = Radius.card
    static let spacing: CGFloat = Spacing.l

    /// The one gradient: Home's summary card.
    static let heroGradient = LinearGradient(
        colors: [Color(light: 0x0F6B7A, dark: 0x0F4C57), Color(light: 0x0B3D4A, dark: 0x0A2A33)],
        startPoint: .topLeading, endPoint: .bottomTrailing)

    static func color(for type: TransactionType) -> Color {
        switch type {
        case .income, .openingBalance: return income
        case .expense: return expense
        case .transfer: return transfer
        case .valuation: return investment
        }
    }

    static func symbol(for type: TransactionType) -> String {
        switch type {
        case .income: return "arrow.down.left"
        case .expense: return "arrow.up.right"
        case .transfer: return "arrow.left.arrow.right"
        case .openingBalance: return "flag"
        case .valuation: return "chart.line.uptrend.xyaxis"
        }
    }
}

extension Color {
    init(light: UInt32, dark: UInt32) {
        self.init(uiColor: UIColor { traits in
            UIColor(hex: traits.userInterfaceStyle == .dark ? dark : light)
        })
    }

    /// "#RRGGBB" → Color.
    init?(hex: String?) {
        guard let hex, hex.count == 7, hex.hasPrefix("#"), let v = UInt32(hex.dropFirst(), radix: 16) else { return nil }
        self.init(uiColor: UIColor(hex: v))
    }
}

extension UIColor {
    convenience init(hex: UInt32) {
        self.init(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

extension Font {
    /// Money: rounded, tabular digits so figures line up and don't jitter.
    static func amount(_ size: CGFloat, weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight, design: .rounded).monospacedDigit()
    }
}

/// The type scale. Screens use these roles rather than ad-hoc sizes so the
/// hierarchy is the same everywhere (all Dynamic Type text styles).
enum Typography {
    /// Primary screen title (PrimaryHeader).
    static let screenTitle = Font.system(.largeTitle, design: .rounded).weight(.bold)
    /// Section headings ("My Accounts", "This month").
    static let sectionTitle = Font.title3.weight(.semibold)
    /// Row titles and body copy.
    static let body = Font.body
    static let rowTitle = Font.body.weight(.medium)
    /// Field and figure labels ("Money in", "Email").
    static let label = Font.footnote.weight(.semibold)
    /// Supporting lines under a row title.
    static let supporting = Font.subheadline
    static let caption = Font.caption
    /// Amount sizes: hero figure, card figure, row figure.
    static let heroAmount = Font.amount(36, weight: .bold)
    static let figureAmount = Font.amount(20, weight: .semibold)
    static let rowAmount = Font.amount(15, weight: .semibold)
}

/// Formats minor units consistently; colours by sign when asked.
struct AmountText: View {
    let minor: Int64
    var currency: String = "KES"
    var font: Font = .amount(17)
    var colored = false
    var showPlus = false
    var strikethrough = false
    /// Fixed colour (e.g. white on the gradient card); overrides `colored`.
    var tint: Color? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Text(text)
            .font(font)
            .foregroundStyle(color)
            .strikethrough(strikethrough)
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            // Figures roll to their new value after a change (a plain
            // swap with Reduce Motion). Display only; values are exact.
            .contentTransition(reduceMotion ? .identity : .numericText(value: Double(minor)))
            .animation(reduceMotion ? nil : Motion.standard, value: minor)
            .accessibilityLabel(accessibilityText)
    }

    private var text: String {
        let base = MoneyFormatter.format(minor, currency: currency)
        return showPlus && minor > 0 ? "+" + base : base
    }

    private var color: Color {
        if let tint { return tint }
        guard colored else { return .primary }
        if minor > 0 { return Theme.income }
        if minor < 0 { return Theme.expense }
        return .primary
    }

    private var accessibilityText: String {
        let words = "\(minor < 0 ? "minus " : "")\(currency) \(MoneyFormatter.plain(minor, currency: currency))"
        return words
    }
}

struct Card<Content: View>: View {
    var padding: CGFloat = Theme.spacing
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) { content }
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous))
    }
}

struct PrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .frame(maxWidth: .infinity, minHeight: 52)
            .foregroundStyle(.white.opacity(isEnabled ? 1 : 0.85))
            .background(isEnabled ? Theme.accent : Theme.disabled,
                        in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .opacity(configuration.isPressed ? 0.92 : 1)
            .animation(Motion.quick, value: configuration.isPressed)
    }
}

extension ButtonStyle where Self == PrimaryButtonStyle {
    static var primary: PrimaryButtonStyle { PrimaryButtonStyle() }
}

/// The secondary action next to or below a primary one: same height and
/// radius, quiet surface with accent text.
struct SecondaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .frame(maxWidth: .infinity, minHeight: 52)
            .foregroundStyle(isEnabled ? Theme.accent : Theme.textTertiary)
            .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1)
            .animation(Motion.quick, value: configuration.isPressed)
    }
}

extension ButtonStyle where Self == SecondaryButtonStyle {
    static var secondary: SecondaryButtonStyle { SecondaryButtonStyle() }
}

/// Tappable cards and tiles: a slight press (opacity only with Reduce Motion).
struct PressableStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(Motion.quick, value: configuration.isPressed)
    }
}

extension ButtonStyle where Self == PressableStyle {
    static var pressable: PressableStyle { PressableStyle() }
}

/// Round icon badge used for accounts, categories and transaction rows.
struct IconBadge: View {
    let symbol: String
    var tint: Color = Theme.accent
    var size: CGFloat = 40

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.42, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(tint.opacity(0.14), in: Circle())
            .accessibilityHidden(true)
    }
}

struct ErrorBanner: View {
    let message: String
    var retry: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.expense)
            Text(message).font(.subheadline).frame(maxWidth: .infinity, alignment: .leading)
            if let retry {
                Button("Retry", action: retry).font(.subheadline.weight(.semibold))
            }
        }
        .padding(14)
        .background(Theme.expense.opacity(0.1), in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
    }
}

struct EmptyStateView: View {
    /// `.standard` is the original look (kept for Activity, which must not
    /// change); `.featured` is the polished look used by the other screens.
    enum Style { case standard, featured }

    let symbol: String
    let title: String
    let message: String
    var actionTitle: String?
    var style: Style = .standard
    var action: (() -> Void)?

    init(style: Style = .standard, symbol: String, title: String, message: String, actionTitle: String? = nil,
         action: (() -> Void)? = nil) {
        self.symbol = symbol
        self.title = title
        self.message = message
        self.actionTitle = actionTitle
        self.style = style
        self.action = action
    }

    var body: some View {
        switch style {
        case .standard: standard
        case .featured: featured
        }
    }

    private var standard: some View {
        VStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 40, weight: .light)).foregroundStyle(.secondary)
            Text(title).font(.headline)
            Text(message).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            if let actionTitle, let action {
                Button(actionTitle, action: action).buttonStyle(.borderedProminent).padding(.top, 4)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity)
    }

    private var featured: some View {
        VStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 24, weight: .medium))
                .foregroundStyle(Theme.accent)
                .frame(width: 56, height: 56)
                .background(Theme.accentSoft, in: Circle())
                .accessibilityHidden(true)
            VStack(spacing: 6) {
                Text(title).font(.headline).multilineTextAlignment(.center)
                Text(message).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let actionTitle, let action {
                Button(action: action) { Text(actionTitle).padding(.horizontal, 20) }
                    .buttonStyle(.secondary)
                    .fixedSize()
                    .padding(.top, 4)
            }
        }
        .padding(.vertical, 28)
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
    }
}

/// Placeholder rows while loading.
struct SkeletonRow: View {
    var body: some View {
        HStack(spacing: 12) {
            Circle().fill(.quaternary).frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 6) {
                RoundedRectangle(cornerRadius: 4).fill(.quaternary).frame(width: 140, height: 12)
                RoundedRectangle(cornerRadius: 4).fill(.quaternary).frame(width: 90, height: 10)
            }
            Spacer()
            RoundedRectangle(cornerRadius: 4).fill(.quaternary).frame(width: 70, height: 12)
        }
        .redacted(reason: .placeholder)
        .accessibilityHidden(true)
    }
}

enum Haptics {
    @MainActor static func success() { UINotificationFeedbackGenerator().notificationOccurred(.success) }
    @MainActor static func error() { UINotificationFeedbackGenerator().notificationOccurred(.error) }
}

/// Editing rules for amount text. Pure functions so they can be unit tested.
/// The text stays in the app's canonical form ("1500.50"; grouping only for
/// display), which MoneyFormatter.parse turns into exact minor units.
enum AmountInput {
    /// Cleans text as the user types: digits and one decimal point; the
    /// locale's decimal separator becomes "."; grouping, letters, signs and
    /// spaces are dropped; no more decimals than the currency allows; no
    /// leading zeros; at most 16 whole digits (the API limit is 10^15 minor units).
    static func sanitize(_ input: String, currency: String, locale: Locale = .current) -> String {
        let exponent = MoneyFormatter.exponent(for: currency)
        let localeDecimal = locale.decimalSeparator ?? "."
        var whole = "", fraction = ""
        var seenPoint = false
        for ch in input {
            let c = String(ch)
            if ch.isASCII && ch.isNumber {
                if seenPoint { fraction += c } else { whole += c }
            } else if (c == "." || c == localeDecimal) && !seenPoint {
                seenPoint = true
            }
            // Anything else (grouping, currency codes, "-", spaces) is dropped.
        }
        while whole.count > 1 && whole.hasPrefix("0") { whole.removeFirst() }
        whole = String(whole.prefix(16))
        guard exponent > 0, seenPoint else { return whole }
        if whole.isEmpty { whole = "0" }
        return whole + "." + String(fraction.prefix(exponent))
    }

    /// Adds thousands grouping for display when not editing: "1500.5" → "1,500.5".
    static func grouped(_ text: String) -> String {
        let parts = text.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard let first = parts.first, !first.isEmpty, first.allSatisfy({ $0.isASCII && $0.isNumber }) else { return text }
        var out = ""
        for (i, ch) in first.reversed().enumerated() {
            if i > 0 && i % 3 == 0 { out.append(",") }
            out.append(ch)
        }
        let groupedWhole = String(out.reversed())
        return parts.count == 2 ? groupedWhole + "." + parts[1] : groupedWhole
    }

    /// Removes display grouping before editing again.
    static func ungrouped(_ text: String) -> String { text.replacingOccurrences(of: ",", with: "") }

    /// Font size that keeps long amounts on one line in the hero style.
    static func heroFontSize(for text: String) -> CGFloat {
        switch text.count {
        case ..<8: return 44
        case ..<11: return 38
        case ..<14: return 32
        case ..<17: return 27
        default: return 23
        }
    }
}

/// The app's single amount input (replaces earlier ad-hoc fields).
///
/// - `.hero`: the amount is the focus of the screen (transactions, payments,
///   contributions, valuations): large, centred, with a quiet underline.
/// - `.field`: a compact row inside a form (opening balance, fees, investment
///   amounts).
///
/// The currency is always passed in (from the account, transaction or the
/// user's base currency); nothing is converted. Text is kept in canonical
/// form and parsed by the screen's view model exactly as before.
struct MoneyInput: View {
    enum Style { case hero, field, inline }

    /// Spoken name, e.g. "Amount" or "Opening balance".
    let label: String
    @Binding var text: String
    let currency: String
    var style: Style = .hero
    var placeholder: String = "0"
    var isInvalid = false
    /// Focus the field when it appears (main amount of a new entry).
    var autoFocus = false

    @FocusState private var isFocused: Bool

    var body: some View {
        Group {
            switch style {
            case .hero: hero
            case .field: field
            case .inline: inline
            }
        }
        .onChange(of: text) { _, new in
            guard isFocused else { return }
            let clean = AmountInput.sanitize(new, currency: currency)
            if clean != new { text = clean }
        }
        .onChange(of: isFocused) { _, focused in
            text = focused ? AmountInput.ungrouped(text) : AmountInput.grouped(text)
        }
        .onAppear { if !isFocused { text = AmountInput.grouped(text) } }
        .task {
            guard autoFocus else { return }
            try? await Task.sleep(for: .milliseconds(350)) // after the sheet settles
            isFocused = true
        }
    }

    private var textField: some View {
        TextField(placeholder, text: $text)
            .keyboardType(MoneyFormatter.exponent(for: currency) > 0 ? .decimalPad : .numberPad)
            .focused($isFocused)
            .autocorrectionDisabled()
            .accessibilityLabel(label)
            .accessibilityValue(spokenValue)
    }

    private var spokenValue: String {
        guard let minor = try? MoneyFormatter.parse(text, currency: currency) else { return "empty" }
        return MoneyFormatter.format(minor, currency: currency)
    }

    private var lineColor: Color {
        if isInvalid { return Theme.expense }
        return isFocused ? Theme.accent : Theme.separator
    }

    private var hero: some View {
        VStack(spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(currency)
                    .font(.system(.title3, design: .rounded).weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                textField
                    .font(.amount(AmountInput.heroFontSize(for: text.isEmpty ? placeholder : text), weight: .bold))
                    .foregroundStyle(isInvalid ? Theme.expense : .primary)
                    .fixedSize()
            }
            Capsule()
                .fill(lineColor)
                .frame(width: isFocused ? 180 : 120, height: 2)
                .animation(.easeOut(duration: 0.2), value: isFocused)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .onTapGesture { isFocused = true }
    }

    /// Right-aligned, no background: for an amount inside a form row.
    private var inline: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Spacer(minLength: 0)
            Text(currency).font(.subheadline.weight(.medium)).foregroundStyle(.secondary).accessibilityHidden(true)
            textField
                .font(.amount(17, weight: .semibold))
                .foregroundStyle(isInvalid ? Theme.expense : .primary)
                .multilineTextAlignment(.trailing)
                .fixedSize()
        }
        .contentShape(Rectangle())
        .onTapGesture { isFocused = true }
    }

    private var field: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(currency)
                .font(.system(.subheadline, design: .rounded).weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            textField
                .font(.amount(20, weight: .semibold))
                .foregroundStyle(isInvalid ? Theme.expense : .primary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
            .strokeBorder(isInvalid ? Theme.expense : (isFocused ? Theme.accent.opacity(0.6) : .clear), lineWidth: 1))
        .contentShape(Rectangle())
        .onTapGesture { isFocused = true }
    }
}

/// Dismisses the keyboard whichever field has focus (used by "Done" buttons,
/// since MoneyInput manages its own focus).
@MainActor
func hideKeyboard() {
    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
}

extension Error {
    var userMessage: String {
        (self as? LocalizedError)?.errorDescription ?? localizedDescription
    }
}
