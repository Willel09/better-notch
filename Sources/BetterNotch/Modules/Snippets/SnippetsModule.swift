import AppKit
import SwiftUI

/// Comma-separated bundle id prefixes where snippets never expand.
let snippetsExcludedKey = prefKey("snippets", "excludedApps")
/// Password managers by default: a trigger must never type into a vault.
let snippetsDefaultExcludedApps = "com.1password,com.agilebits,com.bitwarden"

@MainActor
final class SnippetsModule: NotchModule, ObservableObject {
    let id = "snippets"
    let title = "Snippets"
    let symbol = "text.badge.plus"
    let category = ModuleCategory.files
    let summary = "Type a short trigger, get the full text. Date, time and clipboard variables."
    let hasNotchTab = true
    let preferredHeight: CGFloat = 230
    let permissions: [PermissionKind] = [.accessibility]

    @Published private(set) var snippets: [SnippetItem] = []
    private(set) var isLoaded = false
    private var loading = false
    private let expander = SnippetExpander()

    func start() {
        if !isLoaded && !loading { load() }
        expander.owner = self
        expander.start()
    }

    func stop() {
        expander.stop()
    }

    // MARK: - Storage

    private func load() {
        loading = true
        SnippetStore.queue.async { [weak self] in
            let result = SnippetStore.read()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    switch result {
                    case .loaded(let items):
                        self.snippets = items
                    case .missing:
                        self.snippets = SnippetItem.examples
                        self.persist()
                    case .failed:
                        self.snippets = []
                    }
                    self.isLoaded = true
                    self.loading = false
                }
            }
        }
    }

    private func persist() {
        let items = snippets
        SnippetStore.queue.async { SnippetStore.write(items) }
    }

    func save(_ item: SnippetItem) {
        if let index = snippets.firstIndex(where: { $0.id == item.id }) {
            snippets[index] = item
        } else {
            snippets.insert(item, at: 0)
        }
        persist()
    }

    func confirmDelete(_ item: SnippetItem) {
        let alert = NSAlert()
        alert.messageText = "Delete this snippet?"
        alert.informativeText = "\u{201C}\(item.trigger)\u{201D} will be removed permanently."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn { delete(item.id) }
    }

    func delete(_ id: UUID) {
        snippets.removeAll { $0.id == id }
        persist()
    }

    // MARK: - Exclusions

    var excludedPrefixes: [String] {
        (UserDefaults.standard.string(forKey: snippetsExcludedKey) ?? snippetsDefaultExcludedApps)
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty }
    }

    /// True when the app receiving keystrokes is excluded, or is Better Notch itself (so the editor never expands).
    func isFrontmostExcluded() -> Bool {
        guard let app = NSWorkspace.shared.frontmostApplication else { return false }
        if app.processIdentifier == ProcessInfo.processInfo.processIdentifier { return true }
        guard let bundle = app.bundleIdentifier?.lowercased() else { return false }
        return excludedPrefixes.contains { bundle.hasPrefix($0) }
    }

    // MARK: - Insert from the tab

    /// Collapses the notch, hands focus back to the previous app and pastes the snippet there.
    func insert(_ item: SnippetItem) {
        guard Permissions.isGranted(.accessibility) else {
            Permissions.request(.accessibility)
            return
        }
        Notch.collapse()
        if let panel = NSApp.keyWindow as? NotchPanel { panel.resignKey() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            MainActor.assumeIsolated {
                let clipboard = NSPasteboard.general.string(forType: .string) ?? ""
                let rendered = SnippetTemplate.render(item.text, clipboard: clipboard)
                SnippetPaster.type(rendered.text, cursorTail: rendered.cursorTail, deleting: 0)
            }
        }
    }

    // MARK: - Module surface

    func notchView() -> AnyView { AnyView(SnippetsTab(module: self)) }
    func settingsView() -> AnyView? { AnyView(SnippetsSettings(module: self)) }

    func quickActions() -> [QuickAction] {
        [QuickAction(id: "snippets.open", title: "Open Snippets", symbol: symbol,
                     keywords: ["expand", "text", "template", "shortcut"]) { Notch.open(tab: "snippets") }]
    }
}

// MARK: - Tab

private struct SnippetsTab: View {
    @ObservedObject var module: SnippetsModule

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !Permissions.isGranted(.accessibility) {
                HStack(spacing: 6) {
                    Image(systemName: "lock.shield")
                    Text("Accessibility lets snippets expand as you type and paste on click.")
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    Button("Grant") { Permissions.request(.accessibility) }
                        .controlSize(.small)
                }
                .font(.system(size: 10))
                .foregroundStyle(Theme.secondary)
            }
            ScrollView(.vertical, showsIndicators: false) {
                SnippetListView(module: module, insertOnTap: true)
            }
        }
    }
}

// MARK: - Settings

private struct SnippetsSettings: View {
    @ObservedObject var module: SnippetsModule

    var body: some View {
        Form {
            Section("Snippets") {
                SnippetListView(module: module, insertOnTap: false)
            }
            Section("Variables") {
                Text("{date}, {time} and {clipboard} are filled in when the snippet is used. {cursor} sets where the caret stops.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("Excluded apps") {
                ExcludedAppsEditor()
                Text("Snippets never expand while one of these apps is in front. Each entry matches a bundle id prefix.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

private struct ExcludedAppsEditor: View {
    @AppStorage(snippetsExcludedKey) private var csv = snippetsDefaultExcludedApps
    @State private var newPrefix = ""

    private var prefixes: [String] {
        csv.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    var body: some View {
        ForEach(prefixes, id: \.self) { prefix in
            HStack {
                Text(prefix).font(.system(size: 11, design: .monospaced))
                Spacer()
                Button {
                    csv = prefixes.filter { $0 != prefix }.joined(separator: ",")
                } label: {
                    Image(systemName: "minus.circle")
                }
                .buttonStyle(.plain)
                .help("Remove")
            }
        }
        HStack {
            TextField("Bundle id prefix, e.g. com.example.app", text: $newPrefix)
                .onSubmit(addPrefix)
            Button("Add", action: addPrefix)
                .disabled(newPrefix.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        Button("Restore defaults") { csv = snippetsDefaultExcludedApps }
            .controlSize(.small)
    }

    private func addPrefix() {
        let value = newPrefix.trimmingCharacters(in: .whitespaces).lowercased()
        guard !value.isEmpty else { return }
        if !prefixes.contains(value) {
            csv = (prefixes + [value]).joined(separator: ",")
        }
        newPrefix = ""
    }
}

// MARK: - Shared list (tab and settings)

private struct SnippetListView: View {
    @ObservedObject var module: SnippetsModule
    /// Tab: clicking a row pastes it. Settings: clicking a row edits it.
    let insertOnTap: Bool

    @State private var query = ""
    @State private var editing: SnippetItem?
    @State private var creating = false

    private var shown: [SnippetItem] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return module.snippets }
        return module.snippets.filter {
            $0.trigger.localizedCaseInsensitiveContains(q) || $0.text.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Theme.tertiary)
                    TextField("Search snippets", text: $query)
                        .textFieldStyle(.plain)
                }
                .font(.system(size: 11))
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.card))

                NotchIconButton(symbol: "plus", size: 26, help: "New snippet") {
                    editing = SnippetItem(trigger: "", text: "")
                    creating = true
                }
            }

            if creating, let draft = editing {
                SnippetEditorRow(item: draft, isNew: true, onSave: finish, onCancel: cancel)
            }

            ForEach(shown) { item in
                if editing?.id == item.id && !creating {
                    SnippetEditorRow(item: item, isNew: false, onSave: finish, onCancel: cancel)
                } else {
                    SnippetRow(item: item, insertOnTap: insertOnTap,
                               onInsert: { module.insert(item) },
                               onEdit: {
                                   creating = false
                                   editing = item
                               },
                               onDelete: { module.confirmDelete(item) },
                               onToggle: { on in
                                   var updated = item
                                   updated.enabled = on
                                   module.save(updated)
                               })
                }
            }

            if shown.isEmpty {
                Text(module.snippets.isEmpty ? "No snippets yet. Tap + to add one." : "No snippets match.")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 12)
            }
        }
    }

    private func finish(_ item: SnippetItem) {
        module.save(item)
        editing = nil
        creating = false
    }

    private func cancel() {
        editing = nil
        creating = false
    }
}

private struct SnippetRow: View {
    let item: SnippetItem
    let insertOnTap: Bool
    let onInsert: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void
    let onToggle: (Bool) -> Void

    @State private var hover = false

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.trigger)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(item.enabled ? Theme.accent : Theme.tertiary)
                    .lineLimit(1)
                Text(item.text.replacingOccurrences(of: "\n", with: " "))
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            if hover || !insertOnTap {
                Toggle("", isOn: Binding(get: { item.enabled }, set: onToggle))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
                    .help(item.enabled ? "Disable expansion" : "Enable expansion")
                NotchIconButton(symbol: "pencil", size: 22, help: "Edit", action: onEdit)
                NotchIconButton(symbol: "trash", size: 22, help: "Delete", tint: .red, action: onDelete)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(hover ? Theme.cardHover : Theme.card))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture {
            if insertOnTap { onInsert() } else { onEdit() }
        }
        .help(insertOnTap ? "Click to paste into the app in front" : "")
    }
}

private struct SnippetEditorRow: View {
    @State private var draft: SnippetItem
    let isNew: Bool
    let onSave: (SnippetItem) -> Void
    let onCancel: () -> Void

    init(item: SnippetItem, isNew: Bool, onSave: @escaping (SnippetItem) -> Void, onCancel: @escaping () -> Void) {
        _draft = State(initialValue: item)
        self.isNew = isNew
        self.onSave = onSave
        self.onCancel = onCancel
    }

    private var valid: Bool {
        !draft.trigger.trimmingCharacters(in: .whitespaces).isEmpty
            && !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                TextField("Trigger, e.g. ;sig", text: $draft.trigger)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))
                Toggle("On", isOn: $draft.enabled)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
            }
            TextField("Expands to… {date} {time} {clipboard} {cursor}", text: $draft.text, axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11))
            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .controlSize(.small)
                Button(isNew ? "Add" : "Save") {
                    var out = draft
                    out.trigger = out.trigger.trimmingCharacters(in: .whitespaces)
                    onSave(out)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!valid)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.card))
    }
}
