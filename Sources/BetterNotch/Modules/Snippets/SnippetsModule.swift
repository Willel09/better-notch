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
    let preferredHeight: CGFloat = 258
    let permissions: [PermissionKind] = [.accessibility]

    @Published private(set) var snippets: [SnippetItem] = []
    @Published private(set) var isLoaded = false
    /// Shown in the tab and settings when the file could not be read or written.
    @Published private(set) var storageError: String?
    /// True when the unreadable file could not be moved aside: editing would overwrite it, so it is blocked.
    @Published private(set) var storageBlocked = false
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
                        self.isLoaded = true
                        self.persist()
                    case .failed(let movedTo):
                        self.snippets = []
                        if let movedTo {
                            self.storageError = "snippets.json could not be read. It was kept as \((movedTo as NSString).lastPathComponent) next to it; new snippets start a fresh file."
                        } else {
                            self.storageBlocked = true
                            self.storageError = "snippets.json could not be read or moved aside. Editing is off so the file is not overwritten."
                        }
                    }
                    self.isLoaded = true
                    self.loading = false
                }
            }
        }
    }

    private func persist() {
        guard isLoaded, !storageBlocked else { return }
        let items = snippets
        SnippetStore.queue.async { [weak self] in
            let failure = SnippetStore.write(items)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, !self.storageBlocked else { return }
                    if let failure {
                        self.storageError = "Couldn’t save snippets: \(failure)"
                    } else if self.storageError?.hasPrefix("Couldn’t save") == true {
                        self.storageError = nil
                    }
                }
            }
        }
    }

    /// Editing is possible once the file is loaded and safe to overwrite.
    var canEdit: Bool { isLoaded && !storageBlocked }

    func save(_ item: SnippetItem) {
        guard canEdit else { return }
        if let index = snippets.firstIndex(where: { $0.id == item.id }) {
            snippets[index] = item
        } else {
            snippets.insert(item, at: 0)
        }
        persist()
    }

    func delete(_ id: UUID) {
        guard canEdit else { return }
        snippets.removeAll { $0.id == id }
        persist()
    }

    /// Triggers other than `id`'s, for validation in the editor.
    func otherTriggers(excluding id: UUID, enabledOnly: Bool) -> [String] {
        snippets.filter { $0.id != id && (!enabledOnly || $0.enabled) }.map(\.trigger)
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

/// Re-checks Accessibility trust once a second while a snippets view is on screen,
/// so the permission banner disappears as soon as access is granted.
@MainActor
private final class SnippetsTrustWatcher: ObservableObject {
    @Published private(set) var trusted = Permissions.isGranted(.accessibility)
    private var timer: Timer?

    func begin() {
        guard timer == nil else { return }
        trusted = Permissions.isGranted(.accessibility)
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = Permissions.isGranted(.accessibility)
                if now != self.trusted { self.trusted = now }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func end() {
        timer?.invalidate()
        timer = nil
    }
}

private struct SnippetsStorageBanner: View {
    @ObservedObject var module: SnippetsModule
    var body: some View {
        if let error = module.storageError {
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 10))
                .foregroundStyle(.orange)
                .lineLimit(2)
                .notchHelp(error)
        }
    }
}

// MARK: - Tab

private struct SnippetsTab: View {
    @ObservedObject var module: SnippetsModule
    @StateObject private var trust = SnippetsTrustWatcher()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            NotchHeader("Snippets", subtitle: module.isLoaded ? "\(module.snippets.count) snippets" : nil)
            if !trust.trusted {
                HStack(spacing: 6) {
                    Image(systemName: "lock.shield").foregroundStyle(Theme.orange)
                    Text("Grant Accessibility so snippets expand as you type and paste on click.")
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    NotchPillButton(title: "Grant") { Permissions.request(.accessibility) }
                }
                .font(.system(size: 10))
                .foregroundStyle(Theme.secondary)
            }
            SnippetsStorageBanner(module: module)
            if module.isLoaded {
                ScrollView(.vertical, showsIndicators: false) {
                    SnippetListView(module: module, insertOnTap: true)
                }
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear { trust.begin() }
        .onDisappear { trust.end() }
    }
}

// MARK: - Settings

private struct SnippetsSettings: View {
    @ObservedObject var module: SnippetsModule

    var body: some View {
        Form {
            Section("Snippets") {
                SnippetsStorageBanner(module: module)
                SnippetListView(module: module, insertOnTap: false)
            }
            Section("Variables") {
                Text("{date}, {time} and {clipboard} are filled in when the snippet is used. {cursor} sets where the caret stops.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("A trigger expands the moment its last character is typed, in any app, as long as Accessibility is granted. Expansion pastes the text and then restores your clipboard. Snippets never expand inside Better Notch or in password fields.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if !Permissions.isGranted(.accessibility) {
                    Button("Grant Accessibility") { Permissions.request(.accessibility) }
                }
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
                .notchHelp("Remove")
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
                .background(Capsule().fill(Theme.card))

                NotchIconButton(symbol: "plus", size: 26, help: "New snippet") {
                    editing = SnippetItem(trigger: "", text: "")
                    creating = true
                }
                .accessibilityLabel("New snippet")
                .disabled(!module.canEdit)
            }

            if creating, let draft = editing {
                SnippetEditorRow(item: draft, isNew: true, module: module, onSave: finish, onCancel: cancel)
            }

            ForEach(shown) { item in
                if editing?.id == item.id && !creating {
                    SnippetEditorRow(item: item, isNew: false, module: module, onSave: finish, onCancel: cancel)
                } else {
                    SnippetRow(item: item, insertOnTap: insertOnTap, canEdit: module.canEdit,
                               onInsert: { module.insert(item) },
                               onEdit: {
                                   creating = false
                                   editing = item
                               },
                               onDelete: { module.delete(item.id) },
                               onToggle: { on in
                                   var updated = item
                                   updated.enabled = on
                                   module.save(updated)
                               })
                }
            }

            if shown.isEmpty {
                Text(module.snippets.isEmpty ? "No snippets yet. Click + to add one." : "No snippets match.")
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
    let canEdit: Bool
    let onInsert: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void
    let onToggle: (Bool) -> Void

    @State private var hover = false
    /// Two-step delete: the first click arms it, the second (within a few seconds) deletes.
    @State private var confirmingDelete = false

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.trigger)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(item.enabled ? Theme.blue : Theme.tertiary)
                    .lineLimit(1)
                Text(item.text.replacingOccurrences(of: "\n", with: " "))
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .notchHelp(item.text)
            Spacer(minLength: 6)
            if confirmingDelete {
                Button("Delete") { onDelete() }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.small)
                    .accessibilityLabel("Confirm delete \(item.trigger)")
                Button("Cancel") { confirmingDelete = false }
                    .controlSize(.small)
            } else if canEdit && (hover || !insertOnTap) {
                Toggle("", isOn: Binding(get: { item.enabled }, set: onToggle))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
                    .notchHelp(item.enabled ? "Disable expansion" : "Enable expansion")
                    .accessibilityLabel("Expand \(item.trigger)")
                NotchIconButton(symbol: "pencil", size: 22, help: "Edit", action: onEdit)
                    .accessibilityLabel("Edit \(item.trigger)")
                NotchIconButton(symbol: "trash", size: 22, help: "Delete", tint: .red) { confirmingDelete = true }
                    .accessibilityLabel("Delete \(item.trigger)")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: Theme.rowRadius, style: .continuous).fill(hover ? Theme.rowHover : Theme.row))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture {
            guard !confirmingDelete else { return }
            if insertOnTap { onInsert() } else if canEdit { onEdit() }
        }
        .task(id: confirmingDelete) {
            guard confirmingDelete else { return }
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { confirmingDelete = false }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: insertOnTap ? "Paste" : "Edit") {
            if insertOnTap { onInsert() } else if canEdit { onEdit() }
        }
    }
}

private struct SnippetEditorRow: View {
    @State private var draft: SnippetItem
    let isNew: Bool
    @ObservedObject var module: SnippetsModule
    let onSave: (SnippetItem) -> Void
    let onCancel: () -> Void

    init(item: SnippetItem, isNew: Bool, module: SnippetsModule,
         onSave: @escaping (SnippetItem) -> Void, onCancel: @escaping () -> Void) {
        _draft = State(initialValue: item)
        self.isNew = isNew
        self.module = module
        self.onSave = onSave
        self.onCancel = onCancel
    }

    private var trigger: String { draft.trigger.trimmingCharacters(in: .whitespaces) }

    private var problem: String? {
        SnippetTriggerCheck.error(trigger, others: module.otherTriggers(excluding: draft.id, enabledOnly: false))
    }

    private var warning: String? {
        guard draft.enabled else { return nil }
        return SnippetTriggerCheck.warning(trigger, others: module.otherTriggers(excluding: draft.id, enabledOnly: true))
    }

    private var valid: Bool {
        !trigger.isEmpty && problem == nil
            && !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                TextField("Trigger, e.g. ;sig", text: $draft.trigger)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))
                    .accessibilityLabel("Trigger")
                Toggle("On", isOn: $draft.enabled)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .notchHelp("Expand this trigger while typing")
            }
            TextField("Expands to… {date} {time} {clipboard} {cursor}", text: $draft.text, axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11))
                .accessibilityLabel("Expansion text")
            if let message = problem ?? warning {
                Label(message, systemImage: problem != nil ? "xmark.octagon" : "exclamationmark.triangle")
                    .font(.system(size: 10))
                    .foregroundStyle(problem != nil ? .red : .orange)
                    .lineLimit(2)
                    .notchHelp(message)
            }
            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .controlSize(.small)
                    .keyboardShortcut(.cancelAction)
                Button(isNew ? "Add" : "Save") {
                    var out = draft
                    out.trigger = trigger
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
