import SwiftUI

struct CategoriesView: View {
    @Environment(AppData.self) private var data
    @State private var kind: CategoryKind = .expense
    @State private var showArchived = false
    @State private var editing: Category?
    @State private var showCreate = false
    @State private var errorMessage: String?

    private var visible: [Category] {
        data.categories.filter { $0.kind == kind && $0.status == (showArchived ? .archived : .active) }
    }

    var body: some View {
        List {
            Section {
                Picker("Kind", selection: $kind) {
                    ForEach(CategoryKind.allCases) { Text($0.displayName).tag($0) }
                }
                .pickerStyle(.segmented)
                Toggle("Show archived", isOn: $showArchived)
            }
            if let errorMessage {
                ErrorBanner(message: errorMessage).listRowBackground(Color.clear)
            }
            Section {
                if visible.isEmpty {
                    Text(showArchived ? "No archived categories." : "No categories.").foregroundStyle(.secondary)
                }
                ForEach(visible) { category in
                    Button { editing = category } label: { CategoryRow(category: category) }
                        .buttonStyle(.plain)
                        .swipeActions {
                            if category.status == .active {
                                Button("Archive") { Task { await setArchived(category, true) } }.tint(Theme.pending)
                            } else {
                                Button("Restore") { Task { await setArchived(category, false) } }.tint(Theme.accent)
                            }
                        }
                }
            } footer: {
                Text("Archived categories keep their history but can't be used for new transactions.")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Categories")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showCreate = true } label: { Image(systemName: "plus") }.accessibilityLabel("Add category")
            }
        }
        .refreshable { await data.load() }
        .sheet(item: $editing) { CategoryFormView(category: $0, kind: $0.kind) }
        .sheet(isPresented: $showCreate) { CategoryFormView(category: nil, kind: kind) }
    }

    private func setArchived(_ category: Category, _ archived: Bool) async {
        do {
            _ = archived
                ? try await data.api.archiveCategory(category.id, version: category.version)
                : try await data.api.unarchiveCategory(category.id, version: category.version)
            errorMessage = nil
            Haptics.success()
            await data.didChange()
        } catch {
            errorMessage = error.userMessage
            Haptics.error()
        }
    }
}

struct CategoryRow: View {
    let category: Category

    var body: some View {
        HStack(spacing: 12) {
            IconBadge(symbol: category.icon ?? "tag", tint: Color(hex: category.color) ?? Theme.accent, size: 36)
            Text(category.name)
            Spacer()
            if category.isDefault { Text("Default").font(.caption).foregroundStyle(.secondary) }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

enum CategoryStyle {
    static let icons = [
        "fork.knife", "cart", "car", "bus", "house", "bolt", "drop", "wifi", "phone", "tv",
        "film", "gamecontroller", "bag", "tshirt", "heart", "cross.case", "pills", "graduationcap",
        "book", "airplane", "gift", "creditcard", "banknote", "briefcase", "building.2",
        "chart.line.uptrend.xyaxis", "percent", "person.2", "pawprint", "leaf", "wrench.and.screwdriver", "tag",
    ]
    static let colors = ["#0F6B7A", "#1E8E5A", "#C2413A", "#E07A1F", "#D4A017", "#6A4C93", "#3A6EA5", "#B5487E", "#4A5A7A", "#7A6A4F"]
}

@MainActor
@Observable
final class CategoryFormViewModel {
    let existing: Category?
    let kind: CategoryKind
    var name: String
    var icon: String?
    var color: String?
    var isSubmitting = false
    var errorMessage: String?

    init(category: Category?, kind: CategoryKind) {
        existing = category
        self.kind = category?.kind ?? kind
        name = category?.name ?? ""
        icon = category?.icon ?? "tag"
        color = category?.color ?? CategoryStyle.colors.first
    }

    func submit(api: MonetaAPI) async -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...60).contains(trimmed.count) else {
            errorMessage = "Enter a name (up to 60 characters)."
            return false
        }
        isSubmitting = true
        defer { isSubmitting = false }
        do {
            if let existing {
                _ = try await api.updateCategory(existing.id, UpdateCategoryRequest(
                    name: trimmed, icon: icon, color: color, version: existing.version))
            } else {
                _ = try await api.createCategory(CreateCategoryRequest(name: trimmed, kind: kind, icon: icon, color: color))
            }
            Haptics.success()
            return true
        } catch {
            errorMessage = error.userMessage
            Haptics.error()
            return false
        }
    }
}

struct CategoryFormView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppData.self) private var data
    @State private var model: CategoryFormViewModel

    init(category: Category?, kind: CategoryKind) {
        _model = State(initialValue: CategoryFormViewModel(category: category, kind: kind))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        IconBadge(symbol: model.icon ?? "tag", tint: Color(hex: model.color) ?? Theme.accent, size: 44)
                        TextField("Name", text: $model.name)
                    }
                    LabeledContent("Kind", value: model.kind.displayName)
                }
                Section("Icon") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 6), spacing: 12) {
                        ForEach(CategoryStyle.icons, id: \.self) { symbol in
                            Button { model.icon = symbol } label: {
                                Image(systemName: symbol)
                                    .frame(width: 40, height: 40)
                                    .background(model.icon == symbol ? Theme.accent.opacity(0.2) : Color.clear, in: Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(symbol)
                        }
                    }
                    .padding(.vertical, 4)
                }
                Section("Color") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 5), spacing: 12) {
                        ForEach(CategoryStyle.colors, id: \.self) { hex in
                            Button { model.color = hex } label: {
                                Circle().fill(Color(hex: hex) ?? .gray).frame(width: 32, height: 32)
                                    .overlay(Circle().strokeBorder(.primary, lineWidth: model.color == hex ? 2 : 0).padding(-4))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Color \(hex)")
                        }
                    }
                    .padding(.vertical, 4)
                }
                if let message = model.errorMessage {
                    Section { ErrorBanner(message: message) }.listRowBackground(Color.clear).listRowInsets(EdgeInsets())
                }
            }
            .navigationTitle(model.existing == nil ? "New category" : "Edit category")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if model.isSubmitting { ProgressView() } else {
                        Button("Save") {
                            Task {
                                if await model.submit(api: data.api) {
                                    await data.didChange()
                                    dismiss()
                                }
                            }
                        }
                        .fontWeight(.semibold)
                    }
                }
            }
        }
    }
}
