import SwiftUI

// Building blocks shared by Login and Register, so both screens use the same
// type scale, field metrics, colours and motion.

enum AuthMetrics {
    static let fieldHeight: CGFloat = 54
    static let buttonHeight: CGFloat = 54
    static let horizontalPadding: CGFloat = 24
    static let maxContentWidth: CGFloat = 460
}

/// The Moneta mark: the hexagon glyph on the brand gradient.
struct MonetaMark: View {
    var size: CGFloat = 60

    var body: some View {
        Image(systemName: "circle.hexagongrid.fill")
            .font(.system(size: size * 0.46, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(Theme.heroGradient, in: RoundedRectangle(cornerRadius: size * 0.28, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .strokeBorder(.white.opacity(0.12), lineWidth: 1))
            .shadow(color: Color(light: 0x0F6B7A, dark: 0x000000).opacity(0.25), radius: 14, y: 6)
            .accessibilityHidden(true)
    }
}

/// A soft brand glow behind the top of the auth screens.
struct AuthBackground: View {
    var body: some View {
        ZStack(alignment: .top) {
            Theme.background
            RadialGradient(colors: [Theme.accent.opacity(0.16), .clear], center: .top, startRadius: 0, endRadius: 420)
                .frame(height: 460)
                .offset(y: -120)
        }
        .ignoresSafeArea()
    }
}

/// Label, icon, input and an inline message, with an animated focus ring.
/// The ring is the accent when focused and the error colour when invalid.
struct AuthField<Input: View, Trailing: View>: View {
    let label: String
    let symbol: String
    let isFocused: Bool
    let error: String?
    let input: Input
    let trailing: Trailing
    /// False when another element explains the error (e.g. a requirement row).
    var showsMessage = true

    init(label: String, symbol: String, isFocused: Bool, error: String?, showsMessage: Bool = true,
         @ViewBuilder input: () -> Input, @ViewBuilder trailing: () -> Trailing) {
        self.showsMessage = showsMessage
        self.label = label
        self.symbol = symbol
        self.isFocused = isFocused
        self.error = error
        self.input = input()
        self.trailing = trailing()
    }

    private var ringColor: Color {
        if error != nil { return Theme.expense }
        return isFocused ? Theme.accent : Theme.separator.opacity(0.6)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(label)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Theme.textSecondary)
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(isFocused ? Theme.accent : Theme.textTertiary)
                    .frame(width: 20)
                    .accessibilityHidden(true)
                input
                    .font(.body)
                    .frame(maxWidth: .infinity, alignment: .leading)
                trailing
            }
            .padding(.horizontal, 16)
            .frame(height: AuthMetrics.fieldHeight)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                .strokeBorder(ringColor, lineWidth: isFocused || error != nil ? 1.5 : 1))
            .shadow(color: isFocused ? Theme.accent.opacity(0.12) : .clear, radius: 8, y: 2)
            .animation(Motion.quick, value: isFocused)
            .animation(Motion.quick, value: error)
            AuthMessage(text: showsMessage ? error : nil)
        }
    }
}

extension AuthField where Trailing == EmptyView {
    init(label: String, symbol: String, isFocused: Bool, error: String?, @ViewBuilder input: () -> Input) {
        self.init(label: label, symbol: symbol, isFocused: isFocused, error: error, input: input, trailing: { EmptyView() })
    }
}

/// An inline validation message that fades (and, without Reduce Motion,
/// slides slightly) into place. Reserves no space when empty.
struct AuthMessage: View {
    let text: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if let text {
                Label(text, systemImage: "exclamationmark.circle.fill")
                    .font(.footnote)
                    .foregroundStyle(Theme.expense)
                    .labelStyle(AuthMessageLabelStyle())
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
                    .accessibilityElement(children: .combine)
            }
        }
        .animation(Motion.standard, value: text)
    }
}

private struct AuthMessageLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            configuration.icon.font(.caption)
            configuration.title.fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// The eye button for a password field; the symbol cross-fades.
struct PasswordVisibilityToggle: View {
    @Binding var isVisible: Bool
    var onToggle: () -> Void = {}

    var body: some View {
        Button {
            withAnimation(Motion.quick) { isVisible.toggle() }
            onToggle()
        } label: {
            Image(systemName: isVisible ? "eye.slash" : "eye")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(Theme.textSecondary)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isVisible ? "Hide password" : "Show password")
    }
}

/// One password rule with a live state: neutral, met, or flagged (not met
/// after a submit attempt).
struct PasswordRequirementRow: View {
    let text: String
    let isMet: Bool
    var isFlagged = false

    private var symbol: String {
        if isMet { return "checkmark.circle.fill" }
        return isFlagged ? "exclamationmark.circle.fill" : "circle"
    }

    private var tint: Color {
        if isMet { return Theme.income }
        return isFlagged ? Theme.expense : Theme.textTertiary
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(tint)
                .contentTransition(.symbolEffect(.replace))
            Text(text)
                .font(.footnote)
                .foregroundStyle(isMet ? Theme.textPrimary : (isFlagged ? Theme.expense : Theme.textSecondary))
        }
        .animation(Motion.quick, value: isMet)
        .animation(Motion.quick, value: isFlagged)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(text)
        .accessibilityValue(isMet ? "Met" : (isFlagged ? "Not met, required" : "Not met"))
        .accessibilityIdentifier("auth.requirement")
    }
}

/// The primary auth button: idle → loading → success, always the same
/// height so nothing below it moves. Disabled unless idle and ready.
struct AuthSubmitButton: View {
    enum Phase: Equatable { case idle, loading, success }

    let title: String
    let loadingTitle: String
    let successTitle: String
    let phase: Phase
    let isEnabled: Bool
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var background: Color {
        switch phase {
        case .success: return Theme.income
        case .loading: return Theme.accent
        case .idle: return isEnabled ? Theme.accent : Theme.disabled
        }
    }

    var body: some View {
        Button(action: action) {
            ZStack {
                switch phase {
                case .idle:
                    Text(title).transition(.opacity)
                case .loading:
                    HStack(spacing: 10) {
                        ProgressView().tint(.white)
                        Text(loadingTitle)
                    }
                    .transition(.opacity)
                case .success:
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .transition(reduceMotion ? .opacity : .scale(scale: 0.6).combined(with: .opacity))
                        Text(successTitle)
                    }
                    .transition(.opacity)
                }
            }
            .font(.headline)
            .foregroundStyle(.white.opacity(phase == .idle && !isEnabled ? 0.55 : 1))
            .frame(maxWidth: .infinity)
            .frame(height: AuthMetrics.buttonHeight)
            .background(background, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
            .animation(Motion.standard, value: phase)
            .animation(Motion.quick, value: isEnabled)
        }
        .buttonStyle(AuthPressStyle())
        .disabled(phase != .idle || !isEnabled)
        .accessibilityLabel(phase == .idle ? title : (phase == .loading ? loadingTitle : successTitle))
        .accessibilityIdentifier("auth.submit")
        .sensoryFeedback(.success, trigger: phase == .success)
    }
}

/// A light press: slight scale (none with Reduce Motion).
private struct AuthPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1)
            .opacity(configuration.isPressed ? 0.92 : 1)
            .animation(Motion.quick, value: configuration.isPressed)
    }
}

/// Staggered entrance: fade and a short rise (fade only with Reduce Motion).
struct AuthAppear: ViewModifier {
    let index: Int
    let isVisible: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .opacity(isVisible ? 1 : 0)
            .offset(y: isVisible || reduceMotion ? 0 : 14)
            .animation(reduceMotion ? .easeOut(duration: 0.2)
                       : Motion.screen.delay(Double(index) * Motion.stagger), value: isVisible)
    }
}

extension View {
    func authAppear(_ index: Int, _ isVisible: Bool) -> some View { modifier(AuthAppear(index: index, isVisible: isVisible)) }
}

/// Explains that password reset isn't available yet. Collects nothing.
struct ForgotPasswordSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "key.horizontal.fill")
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(Theme.accent)
                .frame(width: 60, height: 60)
                .background(Theme.accentSoft, in: Circle())
                .accessibilityHidden(true)
                .padding(.top, 28)
            VStack(spacing: 10) {
                Text("Password reset isn't available yet")
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
                Text("Moneta can't reset or recover a password at the moment. If you're signed in on another device, you can keep using it there. A secure reset option is planned.")
                    .font(.subheadline)
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Button("Got it") { dismiss() }
                .buttonStyle(.primary)
        }
        .padding(.horizontal, AuthMetrics.horizontalPadding)
        .padding(.bottom, 16)
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
    }
}
