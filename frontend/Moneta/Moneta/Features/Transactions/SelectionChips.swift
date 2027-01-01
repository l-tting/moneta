import SwiftUI

/// Wraps children onto new lines like text (used for category chips).
struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 8

    private func rows(_ subviews: Subviews, maxWidth: CGFloat) -> [[(index: Int, size: CGSize)]] {
        var rows: [[(Int, CGSize)]] = [[]]
        var x: CGFloat = 0
        for (i, view) in subviews.enumerated() {
            var size = view.sizeThatFits(.unspecified)
            size.width = min(size.width, maxWidth)
            if x > 0 && x + size.width > maxWidth {
                rows.append([])
                x = 0
            }
            rows[rows.count - 1].append((i, size))
            x += size.width + spacing
        }
        return rows
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        let rows = rows(subviews, maxWidth: maxWidth)
        var height: CGFloat = 0
        var widest: CGFloat = 0
        for (n, row) in rows.enumerated() {
            let rowWidth = row.reduce(0) { $0 + $1.size.width } + spacing * CGFloat(max(row.count - 1, 0))
            widest = max(widest, rowWidth)
            height += (row.map(\.size.height).max() ?? 0) + (n > 0 ? lineSpacing : 0)
        }
        return CGSize(width: proposal.width ?? widest, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(subviews, maxWidth: bounds.width) {
            var x = bounds.minX
            let rowHeight = row.map(\.size.height).max() ?? 0
            for item in row {
                subviews[item.index].place(at: CGPoint(x: x, y: y + (rowHeight - item.size.height) / 2),
                                           proposal: ProposedViewSize(item.size))
                x += item.size.width + spacing
            }
            y += rowHeight + lineSpacing
        }
    }
}

/// A horizontal row of account cards (icon, name, balance). Tap to select.
struct AccountChipPicker: View {
    let accounts: [Account]
    @Binding var selection: UUID?
    var tint: Color = Theme.accent
    /// An account that can't be chosen here (e.g. the other side of a transfer).
    var unavailable: UUID?

    var body: some View {
        if accounts.isEmpty {
            Text("Add an account first (Home → My Accounts).")
                .font(.subheadline).foregroundStyle(.secondary)
        } else {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(accounts) { account in
                            card(account).id(account.id)
                        }
                    }
                    .padding(.vertical, 2)
                    .padding(.horizontal, 1)
                }
                .onAppear { if let selection { proxy.scrollTo(selection, anchor: .center) } }
            }
        }
    }

    private func card(_ account: Account) -> some View {
        let selected = selection == account.id
        let blocked = unavailable == account.id
        return Button {
            withAnimation(.snappy(duration: 0.2)) { selection = account.id }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    IconBadge(symbol: account.kind.symbol, tint: selected ? tint : .secondary, size: 32)
                    Spacer()
                    if selected {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(tint).accessibilityHidden(true)
                    }
                }
                Text(account.name).font(.subheadline.weight(.semibold)).foregroundStyle(.primary).lineLimit(1)
                Text(MoneyFormatter.format(account.balance, currency: account.currency))
                    .font(.amount(12, weight: .medium)).foregroundStyle(.secondary).lineLimit(1)
            }
            .padding(12)
            .frame(width: 148, alignment: .leading)
            .background(selected ? tint.opacity(0.12) : Theme.surface,
                        in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                .strokeBorder(selected ? tint : .clear, lineWidth: 2))
            .contentShape(RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(blocked)
        .opacity(blocked ? 0.4 : 1)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(account.name), \(MoneyFormatter.format(account.balance, currency: account.currency))")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .sensoryFeedback(.selection, trigger: selected)
    }
}

/// Category chips (icon in the category's colour + name), wrapping onto lines.
struct CategoryChipPicker: View {
    let categories: [Category]
    @Binding var selection: UUID?

    private static let fallback = Color.accentColor

    var body: some View {
        if categories.isEmpty {
            Text("No categories yet. Add one in Profile → Categories.")
                .font(.subheadline).foregroundStyle(.secondary)
        } else {
            FlowLayout(spacing: 8, lineSpacing: 8) {
                ForEach(categories) { chip($0) }
            }
        }
    }

    private func chip(_ c: Category) -> some View {
        let selected = selection == c.id
        let color = Color(hex: c.color) ?? Self.fallback
        return Button {
            withAnimation(.snappy(duration: 0.2)) { selection = c.id }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: c.icon ?? "tag.fill")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(color)
                Text(c.name).font(.subheadline.weight(selected ? .semibold : .regular))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(selected ? color.opacity(0.18) : Theme.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(selected ? color : Theme.separator, lineWidth: selected ? 1.5 : 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(c.name)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .sensoryFeedback(.selection, trigger: selected)
    }
}

/// A compact field showing the selected category; tapping it opens a bottom
/// sheet with a single-column, scrollable list of categories.
struct CategoryPickerField: View {
    let categories: [Category]
    @Binding var selection: UUID?
    var placeholder = "Choose a category"
    @State private var showSheet = false

    private var selected: Category? { categories.first { $0.id == selection } }

    var body: some View {
        Button { showSheet = true } label: {
            HStack(spacing: 12) {
                CategoryIcon(category: selected)
                Text(selected?.name ?? placeholder)
                    .foregroundStyle(selected == nil ? .secondary : .primary)
                    .lineLimit(1)
                Spacer()
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Category")
        .accessibilityValue(selected?.name ?? "None")
        .accessibilityHint("Opens the list of categories")
        .sheet(isPresented: $showSheet) {
            CategoryPickerSheet(categories: categories, selection: $selection)
                .presentationDetents([.fraction(0.62)])
                .presentationDragIndicator(.visible)
        }
    }
}

/// Small rounded icon in the category's colour.
struct CategoryIcon: View {
    let category: Category?

    var body: some View {
        let color = Color(hex: category?.color) ?? .secondary
        Image(systemName: category?.icon ?? "tag")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(color)
            .frame(width: 30, height: 30)
            .background(color.opacity(0.15), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .accessibilityHidden(true)
    }
}

struct CategoryPickerSheet: View {
    let categories: [Category]
    @Binding var selection: UUID?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if categories.isEmpty {
                    Text("No categories yet. Add one in Profile → Categories.")
                        .font(.subheadline).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(categories) { c in
                        Button {
                            selection = c.id
                            dismiss()
                        } label: {
                            HStack(spacing: 12) {
                                CategoryIcon(category: c)
                                Text(c.name).foregroundStyle(.primary)
                                Spacer()
                                if selection == c.id {
                                    Image(systemName: "checkmark")
                                        .font(.body.weight(.semibold))
                                        .foregroundStyle(Theme.accent)
                                }
                            }
                            .frame(minHeight: 36)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                        .accessibilityAddTraits(selection == c.id ? [.isButton, .isSelected] : .isButton)
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Category")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
    }
}
