import SwiftUI

// Building blocks for entry forms (income, expense, transfer): fields are
// rows inside one quiet surface rather than a card each.

/// A group of rows on one surface; put `FormDivider()` between rows.
struct FormGroup<Content: View>: View {
    var header: String?
    var footer: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let header {
                Text(header)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                    .padding(.horizontal, 16)
            }
            VStack(spacing: 0) { content }
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
            if let footer {
                Text(footer).font(.caption).foregroundStyle(.secondary).padding(.horizontal, 16)
            }
        }
    }
}

struct FormDivider: View {
    var body: some View { Divider().padding(.leading, 16) }
}

/// A label on the left, content on the right, optional error below.
struct FormRow<Content: View>: View {
    let label: String
    var error: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 12) {
                Text(label).foregroundStyle(.primary)
                Spacer(minLength: 8)
                content
            }
            .frame(minHeight: 30)
            if let error { FormError(message: error) }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }
}

/// A text field row: label left, text right-aligned.
struct FormTextRow: View {
    let label: String
    let placeholder: String
    @Binding var text: String
    var error: String?
    var capitalization: TextInputAutocapitalization = .sentences

    var body: some View {
        FormRow(label: label, error: error) {
            TextField(placeholder, text: $text)
                .multilineTextAlignment(.trailing)
                .textInputAutocapitalization(capitalization)
                .foregroundStyle(.primary)
        }
    }
}

struct FormError: View {
    let message: String
    var body: some View {
        Label(message, systemImage: "exclamationmark.circle")
            .font(.caption)
            .foregroundStyle(Theme.expense)
    }
}

/// A row showing the chosen account; tapping opens a sheet to pick one.
/// `unavailable` (e.g. the other side of a transfer) can't be chosen.
struct AccountPickerRow: View {
    let label: String
    let accounts: [Account]
    @Binding var selection: UUID?
    var unavailable: UUID?
    var unavailableReason = "Already selected"
    var error: String?
    @State private var showSheet = false

    private var selected: Account? { accounts.first { $0.id == selection } }

    var body: some View {
        Button { showSheet = true } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 12) {
                    Text(label).foregroundStyle(.primary)
                    Spacer(minLength: 8)
                    if let a = selected {
                        AccountSummary(account: a)
                    } else {
                        Text(accounts.isEmpty ? "No accounts yet" : "Choose").foregroundStyle(.secondary)
                    }
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                }
                .frame(minHeight: 30)
                if let error { FormError(message: error) }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(accounts.isEmpty)
        .accessibilityLabel(label)
        .accessibilityValue(selected?.name ?? "None")
        .sheet(isPresented: $showSheet) {
            AccountPickerSheet(title: label, accounts: accounts, selection: $selection,
                               unavailable: unavailable, unavailableReason: unavailableReason)
                .presentationDetents([.fraction(0.62)])
                .presentationDragIndicator(.visible)
        }
    }
}

/// Icon + name, with the balance underneath, right-aligned.
struct AccountSummary: View {
    let account: Account

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .trailing, spacing: 1) {
                Text(account.name).foregroundStyle(.primary).lineLimit(1)
                Text(MoneyFormatter.format(account.balance, currency: account.currency))
                    .font(.amount(12, weight: .regular)).foregroundStyle(.secondary).lineLimit(1)
            }
            IconBadge(symbol: account.kind.symbol, size: 28)
        }
    }
}

struct AccountPickerSheet: View {
    let title: String
    let accounts: [Account]
    @Binding var selection: UUID?
    var unavailable: UUID?
    var unavailableReason: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(accounts) { a in
                let blocked = a.id == unavailable
                Button {
                    selection = a.id
                    dismiss()
                } label: {
                    HStack(spacing: 12) {
                        IconBadge(symbol: a.kind.symbol, size: 32)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(a.name).foregroundStyle(.primary)
                            Text(blocked ? unavailableReason : a.kind.displayName)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        AmountText(minor: a.balance, currency: a.currency, font: .amount(14, weight: .medium))
                        Image(systemName: "checkmark").font(.body.weight(.semibold))
                            .foregroundStyle(Theme.accent).opacity(selection == a.id ? 1 : 0)
                    }
                    .frame(minHeight: 40)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(blocked)
                .opacity(blocked ? 0.4 : 1)
                .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                .accessibilityAddTraits(selection == a.id ? [.isButton, .isSelected] : .isButton)
            }
            .listStyle(.plain)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }
}

/// The primary action, pinned to the bottom (above the keyboard when it's
/// open), with loading and disabled states. One tap while saving is ignored.
struct SubmitBar: View {
    let title: String
    let isSubmitting: Bool
    let isEnabled: Bool
    var hint: String?
    /// Shown briefly after a successful save, before the screen closes.
    var succeeded = false
    let action: () -> Void

    var body: some View {
        VStack(spacing: 6) {
            Button {
                guard !isSubmitting && !succeeded else { return }
                hideKeyboard()
                action()
            } label: {
                ZStack {
                    if succeeded {
                        Label("Saved", systemImage: "checkmark.circle.fill").transition(.opacity)
                    } else if isSubmitting {
                        HStack(spacing: 10) { ProgressView().tint(.white); Text("Saving…") }.transition(.opacity)
                    } else {
                        Text(title).transition(.opacity)
                    }
                }
                .animation(Motion.standard, value: isSubmitting)
                .animation(Motion.standard, value: succeeded)
            }
            .buttonStyle(.primary)
            .disabled(!isEnabled || isSubmitting || succeeded)
            if let hint, !isEnabled && !isSubmitting {
                Text(hint).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 8)
        .background(.bar)
    }
}

/// A row showing the chosen category; tapping opens the category sheet.
struct CategoryPickerRow: View {
    var label = "Category"
    let categories: [Category]
    @Binding var selection: UUID?
    var placeholder = "Choose"
    var error: String?
    @State private var showSheet = false

    private var selected: Category? { categories.first { $0.id == selection } }

    var body: some View {
        Button { showSheet = true } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 12) {
                    Text(label).foregroundStyle(.primary)
                    Spacer(minLength: 8)
                    Text(selected?.name ?? placeholder)
                        .foregroundStyle(selected == nil ? .secondary : .primary)
                        .lineLimit(1)
                    if selected != nil { CategoryIcon(category: selected).scaleEffect(0.9) }
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                }
                .frame(minHeight: 30)
                if let error { FormError(message: error) }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityValue(selected?.name ?? "None")
        .sheet(isPresented: $showSheet) {
            CategoryPickerSheet(categories: categories, selection: $selection)
                .presentationDetents([.fraction(0.62)])
                .presentationDragIndicator(.visible)
        }
    }
}
