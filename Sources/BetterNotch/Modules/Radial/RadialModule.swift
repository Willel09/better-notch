import SwiftUI
import AppKit
import Carbon.HIToolbox

@MainActor
final class RadialModule: NotchModule, ObservableObject {
    let id = "radial"
    let title = "Radial Menu"
    let symbol = "circle.circle"
    let category = ModuleCategory.utilities
    let summary = "A customizable wheel of apps and actions around your pointer."
    let hasNotchTab = false

    private let store = RadialStore()
    private let panel = RadialPanelController()
    private var hotKey: HotKey?
    private var shortcut: Shortcut?
    private let shortcutKey = prefKey("radial", "hotkey")
    private static let defaultShortcut = Shortcut(keyCode: UInt32(kVK_Space), modifiers: NSEvent.ModifierFlags([.control, .option]).rawValue)

    func start() {
        if store.needsSeed { store.seedIfNeeded(actions: ModuleRegistry.shared.allQuickActions.filter { !$0.id.hasPrefix("radial") }) }
        registerHotKey()
    }

    func stop() {
        hotKey = nil
        panel.close(restoreFocus: false)
    }

    private func registerHotKey() {
        hotKey = nil
        shortcut = Shortcut.load(shortcutKey, default: Self.defaultShortcut)
        guard let s = shortcut else { return }
        hotKey = HotKey(keyCode: s.keyCode, modifiers: s.flags) { [weak self] in self?.toggle() }
    }

    func toggle() {
        if panel.isOpen { panel.close(restoreFocus: true); return }
        let bid = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        panel.show(items: store.items(forBundleID: bid), holdKeyCode: shortcut?.keyCode)
    }

    func quickActions() -> [QuickAction] {
        [QuickAction(id: "radial.show", title: "Show Radial Menu", symbol: symbol, keywords: ["wheel", "pie"]) { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self?.toggle() }
        }]
    }

    func settingsView() -> AnyView {
        AnyView(RadialSettingsView(store: store, shortcutKey: shortcutKey, defaultShortcut: Self.defaultShortcut) { [weak self] in
            self?.registerHotKey()
        })
    }
}

// MARK: - Settings

private struct RadialSettingsView: View {
    @ObservedObject var store: RadialStore
    let shortcutKey: String
    let defaultShortcut: Shortcut
    var onShortcutChange: () -> Void

    @State private var profileID: UUID?
    @State private var path: [UUID] = []
    @State private var urlText = ""

    private var profileIndex: Int? {
        store.profiles.firstIndex { $0.id == profileID } ?? store.profiles.firstIndex { $0.bundleID == nil }
    }

    private var ring: [RadialItem] {
        guard let pi = profileIndex else { return [] }
        return radialResolve(store.profiles[pi].items, path: path)
    }

    private func mutate(_ body: (inout [RadialItem]) -> Void) {
        guard let pi = profileIndex else { return }
        var items = store.profiles[pi].items
        radialMutate(&items, path: path[...], body)
        store.profiles[pi].items = items
    }

    private func add(_ item: RadialItem) {
        mutate { if $0.count < radialMaxItems { $0.append(item) } }
    }

    var body: some View {
        Form {
            Section("Shortcut") {
                HStack {
                    Text("Open wheel")
                    Spacer()
                    ShortcutRecorder(key: shortcutKey, defaultShortcut: defaultShortcut) { _ in onShortcutChange() }
                }
                Text("Hold the shortcut, move toward a slice and release to select. Or tap it and click a slice. While open: 1–8 pick a slice, Return picks the highlighted one, Delete goes back, Esc closes.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Profile") {
                Picker("Editing", selection: Binding(get: { profileIndex.map { store.profiles[$0].id } ?? UUID() },
                                                     set: { profileID = $0; path = [] })) {
                    ForEach(store.profiles) { Text($0.bundleID == nil ? "Default" : $0.name).tag($0.id) }
                }
                HStack {
                    Button("Add app profile…", action: addProfile)
                    if let pi = profileIndex, store.profiles[pi].bundleID != nil {
                        Button("Delete profile", role: .destructive) {
                            store.profiles.remove(at: pi); profileID = nil; path = []
                        }
                    }
                }
                Text("An app profile replaces the default wheel while that app is frontmost.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section(header: header) {
                if ring.isEmpty { Text("No items yet.").foregroundStyle(.secondary) }
                ForEach(Array(ring.enumerated()), id: \.element.id) { i, item in
                    row(i, item)
                }
                Text("\(ring.count) / \(radialMaxItems) slices").font(.caption).foregroundStyle(.secondary)
            }

            Section("Add") {
                if ring.count >= radialMaxItems {
                    Text("This wheel is full. Remove a slice to add another.").font(.caption).foregroundStyle(.orange)
                }
                Group {
                HStack {
                    Button("App…", action: addApp)
                    Button("File / Folder…", action: addFile)
                    Button("Submenu") { add(RadialItem(kind: .submenu, title: "Submenu")) }
                }
                Menu("Action…") {
                    let actions = ModuleRegistry.shared.allQuickActions
                    if actions.isEmpty { Text("No actions available") }
                    ForEach(actions, id: \.id) { a in
                        Button { add(RadialItem(kind: .action, title: a.title, value: a.id, symbol: a.symbol)) } label: {
                            Label(a.title, systemImage: a.symbol)
                        }
                    }
                }
                HStack {
                    TextField("https://…", text: $urlText)
                    Button("Add URL") {
                        let u = urlText.trimmingCharacters(in: .whitespaces)
                        guard !u.isEmpty else { return }
                        let host = URL(string: u.contains("://") ? u : "https://" + u)?.host ?? u
                        add(RadialItem(kind: .url, title: host.replacingOccurrences(of: "www.", with: ""), value: u))
                        urlText = ""
                    }
                }
                }
                .disabled(ring.count >= radialMaxItems)
            }
        }
        .formStyle(.grouped)
    }

    private var header: some View {
        HStack {
            Text(path.isEmpty ? "Items" : "Submenu items")
            if !path.isEmpty { Button("‹ Back") { path.removeLast() }.buttonStyle(.borderless) }
        }
    }

    private func row(_ i: Int, _ item: RadialItem) -> some View {
        HStack(spacing: 8) {
            icon(item).frame(width: 20, height: 20)
            TextField("Title", text: Binding(get: { item.title }, set: { v in
                mutate { if let k = $0.firstIndex(where: { $0.id == item.id }) { $0[k].title = v } }
            }))
            Text(kindLabel(item)).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).frame(maxWidth: 140, alignment: .trailing).notchHelp(kindLabel(item))
            if item.kind == .submenu { Button("Edit") { path.append(item.id) }.buttonStyle(.borderless) }
            Button { move(i, -1) } label: { Image(systemName: "chevron.up") }.buttonStyle(.borderless).disabled(i == 0)
            Button { move(i, 1) } label: { Image(systemName: "chevron.down") }.buttonStyle(.borderless).disabled(i == ring.count - 1)
            Button { mutate { $0.removeAll { $0.id == item.id } } } label: { Image(systemName: "trash") }.buttonStyle(.borderless)
        }
    }

    private func move(_ i: Int, _ d: Int) {
        mutate { if $0.indices.contains(i), $0.indices.contains(i + d) { $0.swapAt(i, i + d) } }
    }

    @ViewBuilder private func icon(_ item: RadialItem) -> some View {
        switch item.kind {
        case .app, .file: Image(nsImage: NSWorkspace.shared.icon(forFile: item.value)).resizable()
        case .url: Image(systemName: "link")
        case .action: Image(systemName: item.symbol.isEmpty ? "bolt.fill" : item.symbol)
        case .submenu: Image(systemName: "ellipsis.circle")
        }
    }

    private func kindLabel(_ item: RadialItem) -> String {
        switch item.kind {
        case .app: return "App"
        case .file: return (item.value as NSString).lastPathComponent
        case .url: return item.value
        case .action: return "Action"
        case .submenu: return "\(item.children.count) items"
        }
    }

    private func pickApp() -> URL? {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.application]
        p.directoryURL = URL(fileURLWithPath: "/Applications")
        p.allowsMultipleSelection = false
        return p.runModal() == .OK ? p.url : nil
    }

    private func addApp() {
        guard let u = pickApp() else { return }
        add(RadialItem(kind: .app, title: u.deletingPathExtension().lastPathComponent, value: u.path))
    }

    private func addFile() {
        let p = NSOpenPanel()
        p.canChooseFiles = true
        p.canChooseDirectories = true
        p.allowsMultipleSelection = false
        guard p.runModal() == .OK, let u = p.url else { return }
        add(RadialItem(kind: .file, title: u.lastPathComponent, value: u.path))
    }

    private func addProfile() {
        guard let u = pickApp(), let bid = Bundle(url: u)?.bundleIdentifier else { return }
        if let existing = store.profiles.first(where: { $0.bundleID == bid }) { profileID = existing.id; path = []; return }
        let prof = RadialProfile(name: u.deletingPathExtension().lastPathComponent, bundleID: bid, items: [])
        store.profiles.append(prof)
        profileID = prof.id
        path = []
    }
}
