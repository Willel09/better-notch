import AppKit
import Combine
import SwiftUI

@MainActor
enum SettingsWindow {
    private static var window: NSWindow?
    private static let nav = SettingsNav()

    /// Opens Settings on a module's page (nil = keep the current page, default Features).
    static func show(module: String?) {
        if let module, ModuleRegistry.shared.module(module) != nil { nav.selection = "m:" + module }
        else if nav.selection == nil { nav.selection = "features" }
        present()
    }

    /// Opens Settings on a fixed page: "general", "features", "tabs", "permissions", "about" or "m:<id>".
    static func show(page: String) {
        nav.selection = page.isEmpty ? "features" : page
        present()
    }

    private static func present() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 880, height: 620),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.title = "Better Notch"
            w.titlebarAppearsTransparent = true
            w.isReleasedWhenClosed = false
            w.minSize = NSSize(width: 760, height: 520)
            w.contentView = NSHostingView(rootView: SettingsRoot(nav: nav))
            w.setFrameAutosaveName("BetterNotchSettings")
            if !w.setFrameUsingName("BetterNotchSettings") { w.center() }
            window = w
        }
        Notch.collapse()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

@MainActor
final class SettingsNav: ObservableObject { @Published var selection: String? = "features" }

struct SettingsRoot: View {
    @ObservedObject var nav: SettingsNav
    @ObservedObject var registry = ModuleRegistry.shared
    @State private var search = ""

    private func matches(_ m: NotchModule) -> Bool {
        let q = search.trimmingCharacters(in: .whitespaces)
        return q.isEmpty || m.title.localizedCaseInsensitiveContains(q) || m.summary.localizedCaseInsensitiveContains(q)
            || m.category.rawValue.localizedCaseInsensitiveContains(q)
    }

    private var installed: [NotchModule] {
        registry.enabled.filter(matches).sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    private var available: [NotchModule] {
        guard !search.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
        return registry.all.filter { !registry.isEnabled($0.id) && matches($0) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $nav.selection) {
                if search.isEmpty {
                    Section {
                        Label("General", systemImage: "gearshape").tag("general")
                        Label("Features", systemImage: "square.grid.2x2").tag("features")
                        Label("Notch tabs", systemImage: "rectangle.3.group").tag("tabs")
                        Label("Live Activities", systemImage: "bolt.fill").tag("activities")
                        Label("Permissions", systemImage: "lock.shield").tag("permissions")
                        Label("About", systemImage: "info.circle").tag("about")
                    }
                }
                Section("Installed") {
                    if installed.isEmpty {
                        Text(search.isEmpty ? "Nothing installed" : "No match").foregroundStyle(.secondary)
                    }
                    ForEach(installed, id: \.id) { m in
                        Label(m.title, systemImage: m.symbol).tag("m:" + m.id)
                    }
                }
                if !available.isEmpty {
                    Section("Not installed") {
                        ForEach(available, id: \.id) { m in
                            Label(m.title, systemImage: m.symbol).foregroundStyle(.secondary).tag("m:" + m.id)
                        }
                    }
                }
            }
            .searchable(text: $search, placement: .sidebar, prompt: "Search features")
            .navigationSplitViewColumnWidth(min: 200, ideal: 230)
        } detail: {
            ScrollView {
                detail
                    .frame(maxWidth: 760, alignment: .topLeading)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(24)
            }
            .id(nav.selection ?? "features")
        }
        .frame(minWidth: 760, minHeight: 520)
    }

    @ViewBuilder private var detail: some View {
        switch nav.selection ?? "features" {
        case "general": GeneralSettings()
        case "features": FeaturesHub(nav: nav)
        case "tabs": TabsSettings()
        case "activities":
            if let m = registry.module("liveactivities") { ModuleSettingsPage(module: m) }
        case "permissions": PermissionsSettings()
        case "about": AboutView(nav: nav)
        case let s where s.hasPrefix("m:"):
            if let m = registry.module(String(s.dropFirst(2))) { ModuleSettingsPage(module: m) }
            else { SettingsEmptyState(symbol: "questionmark.square.dashed", title: "Feature not found", detail: "It may have been removed in this version.") }
        default: FeaturesHub(nav: nav)
        }
    }
}

struct SettingsHeader: View {
    let title: String
    let subtitle: String
    let symbol: String
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 20, weight: .semibold)).foregroundStyle(Theme.onAccent)
                .frame(width: 40, height: 40)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.accent.gradient))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Text(subtitle).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.bottom, 6)
    }
}

struct SettingsEmptyState: View {
    let symbol: String
    let title: String
    let detail: String
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 28)).foregroundStyle(.secondary)
            Text(title).font(.headline)
            Text(detail).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }
}

// MARK: - Module page

struct ModuleSettingsPage: View {
    let module: NotchModule
    @ObservedObject var registry = ModuleRegistry.shared
    @StateObject private var perms = PermissionStatusModel()

    var body: some View {
        let on = registry.isEnabled(module.id)
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                SettingsHeader(title: module.title, subtitle: module.summary, symbol: module.symbol)
                Spacer()
                Toggle("Installed", isOn: Binding(get: { on }, set: { registry.setEnabled(module.id, $0) }))
                    .toggleStyle(.switch)
                    .accessibilityLabel("Install \(module.title)")
            }
            if on && module.hasNotchTab {
                HStack {
                    Button { Notch.open(tab: module.id) } label: { Label("Show in notch", systemImage: "capsule.portrait.tophalf.filled") }
                    Button { ModuleWindow.open(module) } label: { Label("Open in window", systemImage: "macwindow") }
                }
                .controlSize(.small)
            }
            if !module.permissions.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Permissions").font(.headline)
                    ForEach(module.permissions) { k in
                        let granted = perms.granted[k] ?? false
                        HStack {
                            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle")
                                .foregroundStyle(granted ? .green : .orange)
                                .accessibilityLabel(granted ? "Granted" : "Not granted")
                            VStack(alignment: .leading, spacing: 1) {
                                Text(Permissions.title(k)).font(.system(size: 13, weight: .semibold))
                                Text(Permissions.explanation(k)).font(.system(size: 11)).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if !granted { Button("Grant") { Permissions.request(k) } }
                        }
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.04)))
                    }
                }
            }
            if !on {
                Text("This feature is not installed. It does not run and uses no resources until you switch it on.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let view = module.settingsView() {
                view.disabled(!on).opacity(on ? 1 : 0.55)
            } else if on {
                Text("This feature has no settings.").font(.callout).foregroundStyle(.secondary)
            }
        }
        .onAppear { perms.watch(module.permissions) }
        .onDisappear { perms.stop() }
    }
}

/// Polls permission status while a page is visible (TCC has no change notification).
@MainActor
final class PermissionStatusModel: ObservableObject {
    @Published private(set) var granted: [PermissionKind: Bool] = [:]
    private var kinds: [PermissionKind] = []
    private var timer: Timer?
    private var bag = Set<AnyCancellable>()

    func watch(_ kinds: [PermissionKind]) {
        self.kinds = kinds
        refresh()
        timer?.invalidate()
        guard !kinds.isEmpty else { return }
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
        t.tolerance = 0.5
        RunLoop.main.add(t, forMode: .common)
        timer = t
        bag.removeAll()
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .merge(with: NotificationCenter.default.publisher(for: .permissionsChanged))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &bag)
    }

    func stop() { timer?.invalidate(); timer = nil; bag.removeAll() }

    func refresh() {
        var g: [PermissionKind: Bool] = [:]
        for k in kinds { g[k] = Permissions.isGranted(k) }
        if g != granted { granted = g }
    }
}

// MARK: - General

struct GeneralSettings: View {
    @ObservedObject var s = AppSettings.shared
    @State private var confirmReset = false

    private var hasPhysicalNotch: Bool { NSScreen.screens.contains { $0.safeAreaInsets.top > 0 } }
    private var autoWidth: CGFloat { NotchApp.primaryScreen().map(AppSettings.autoPanelWidth(for:)) ?? 700 }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsHeader(title: "General", subtitle: "How the notch looks and behaves.", symbol: "gearshape")
            Form {
                Section("Startup") {
                    Toggle("Launch at login", isOn: Binding(get: { s.launchAtLogin }, set: { s.launchAtLogin = $0 }))
                    if s.launchAtLoginNeedsApproval {
                        HStack {
                            Text("Approve Better Notch in Login Items to finish.").foregroundStyle(.secondary)
                            Spacer()
                            Button("Open Login Items") { s.openLoginItemsSettings() }
                        }
                    }
                    if let err = s.launchAtLoginError {
                        Label(err, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.callout)
                    }
                }
                Section("Notch") {
                    Picker("Show the notch on", selection: $s.displayMode) { ForEach(NotchDisplayMode.allCases) { Text($0.rawValue).tag($0) } }
                    Picker("Open with", selection: $s.openTrigger) { ForEach(OpenTrigger.allCases) { Text($0.rawValue).tag($0) } }
                    LabeledContent("Hover delay") {
                        HStack {
                            Slider(value: $s.hoverDelay, in: 0...1, step: 0.05).frame(maxWidth: 220)
                            Text(String(format: "%.2f s", s.hoverDelay)).monospacedDigit().frame(width: 52, alignment: .trailing)
                        }
                    }
                    .disabled(s.openTrigger != .hover)
                    LabeledContent {
                        HStack {
                            Toggle("Auto", isOn: $s.autoWidth).toggleStyle(.checkbox)
                            Slider(value: $s.expandedWidth, in: 600...1000, step: 10).frame(maxWidth: 180).disabled(s.autoWidth)
                            Text(s.autoWidth ? "\(Int(autoWidth)) pt" : "\(Int(s.expandedWidth)) pt").monospacedDigit().frame(width: 52, alignment: .trailing)
                                .foregroundStyle(s.autoWidth ? .secondary : .primary)
                        }
                    } label: {
                        Text("Open width")
                        Text("Auto follows the display: about half its width (700–1000 pt).")
                    }
                    Toggle("Keep the open notch open until I close it", isOn: $s.stayOpen)
                        .help("Closes with Esc, a click outside or the collapse button. Right-click the tab bar to keep it open just once.")
                    LabeledContent {
                        HStack {
                            Slider(value: $s.simulatedNotchWidth, in: 120...260, step: 2).frame(maxWidth: 220)
                            Text("\(Int(s.simulatedNotchWidth)) pt").monospacedDigit().frame(width: 52, alignment: .trailing)
                        }
                    } label: {
                        Text("Simulated notch width")
                        Text(hasPhysicalNotch ? "Used on displays without a notch." : "This Mac has no notch, so Better Notch draws one.")
                    }
                    Toggle("Compact tab bar (fit more icons under the notch)", isOn: $s.compactTabs)
                    LabeledContent("Toggle the notch") {
                        ShortcutRecorder(key: AppDelegate.toggleShortcutKey) { _ in
                            NotificationCenter.default.post(name: .notchToggleShortcutChanged, object: nil)
                        }
                    }
                }
                Section {
                    Toggle("Open by hovering the top centre", isOn: $s.noNotchHoverOpen)
                    Toggle("Open by clicking the top centre", isOn: $s.noNotchClickOpen)
                    Toggle("Show live activities as a small pill", isOn: $s.noNotchLivePill)
                } header: {
                    Text("Displays without a notch")
                } footer: {
                    Text("Nothing is drawn while closed. Swipe down with two fingers at the top centre of the screen to open; swipe up on the panel's top edge to close.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Appearance") {
                    HStack {
                        ColorPicker("Accent color", selection: Binding(
                            get: { Color(nsColor: s.accentNSColor) },
                            set: { s.accentHex = NSColor($0).hexString }), supportsOpacity: false)
                        if s.accentHex.uppercased() != AppSettings.defaultAccentHex {
                            Button("Reset") { s.accentHex = AppSettings.defaultAccentHex }.controlSize(.small)
                        }
                    }
                    LabeledContent("Live activities beside the notch") {
                        HStack {
                            Button("Manage…") { SettingsWindow.show(page: "activities") }.controlSize(.small)
                            Toggle("", isOn: $s.showLiveActivities).labelsHidden().toggleStyle(.switch)
                        }
                    }
                    Toggle("Haptic feedback on open", isOn: $s.haptics)
                    Toggle("Hide when an app is fullscreen", isOn: $s.hideInFullscreen)
                }
                Section {
                    HStack {
                        Button("Export Settings…") { SettingsIO.export() }
                        Button("Import Settings…") { SettingsIO.importFile() }
                        Spacer()
                        Button("Restore Defaults…") { confirmReset = true }
                    }
                } header: {
                    Text("Backup")
                } footer: {
                    Text("Exports never include API keys, tokens or passwords.").font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
        }
        .confirmationDialog("Restore the default look and behavior?", isPresented: $confirmReset) {
            Button("Restore Defaults", role: .destructive) { s.resetToDefaults() }
        } message: {
            Text("Installed features and their settings stay as they are.")
        }
    }
}

enum SettingsIO {
    @MainActor static func export() {
        let p = NSSavePanel()
        p.nameFieldStringValue = "BetterNotch-settings.plist"
        p.allowedContentTypes = [.propertyList]
        p.canCreateDirectories = true
        NSApp.activate(ignoringOtherApps: true)
        guard p.runModal() == .OK, let url = p.url else { return }
        let all = UserDefaults.standard.dictionaryRepresentation()
        let dict = all.filter { SettingsExportPolicy.isExportable($0.key) }
        let skipped = all.keys.filter { ($0.hasPrefix("core.") || $0.hasPrefix("module.")) && SettingsExportPolicy.isSensitive($0) }.count
        do {
            let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
            try data.write(to: url, options: .atomic)
            alert("Settings exported", "\(dict.count) settings saved." + (skipped > 0 ? " \(skipped) secret value(s) were left out." : ""))
        } catch {
            alert("Could not export settings", error.localizedDescription, style: .warning)
        }
    }

    @MainActor static func importFile() {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.propertyList]
        p.allowsMultipleSelection = false
        NSApp.activate(ignoringOtherApps: true)
        guard p.runModal() == .OK, let url = p.url else { return }
        guard let data = try? Data(contentsOf: url),
              let d = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            alert("Could not import settings", "The file is not a Better Notch settings file.", style: .warning)
            return
        }
        let entries = d.filter { SettingsExportPolicy.isExportable($0.key) }
        guard !entries.isEmpty else {
            alert("Nothing to import", "The file contains no Better Notch settings.", style: .warning)
            return
        }
        for (k, v) in entries { UserDefaults.standard.set(v, forKey: k) }
        ModuleRegistry.shared.reloadFromDefaults()
        AppSettings.shared.reload()
        NotificationCenter.default.post(name: .notchToggleShortcutChanged, object: nil)

        let a = NSAlert()
        a.messageText = "Imported \(entries.count) settings"
        a.informativeText = "Some features read their settings at launch. Restart Better Notch to apply everything."
        a.addButton(withTitle: "Restart Now")
        a.addButton(withTitle: "Later")
        if a.runModal() == .alertFirstButtonReturn { relaunch() }
    }

    @MainActor static func relaunch() {
        let bundle = Bundle.main.bundleURL
        guard bundle.pathExtension == "app" else { NSApp.terminate(nil); return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        // Wait for this process to exit, then reopen the bundle.
        p.arguments = ["-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"$2\"", "sh",
                       String(ProcessInfo.processInfo.processIdentifier), bundle.path]
        try? p.run()
        NSApp.terminate(nil)
    }

    @MainActor private static func alert(_ title: String, _ text: String, style: NSAlert.Style = .informational) {
        let a = NSAlert()
        a.alertStyle = style
        a.messageText = title
        a.informativeText = text
        a.runModal()
    }
}

// MARK: - Features hub

struct FeaturesHub: View {
    @ObservedObject var nav: SettingsNav
    @ObservedObject var registry = ModuleRegistry.shared
    @State private var query = ""
    @State private var pendingPreset: (name: String, ids: [String])?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsHeader(title: "Features",
                           subtitle: "Install only what you use. Uninstalled features never load. \(registry.enabledIDs.count) of \(registry.all.count) installed.",
                           symbol: "square.grid.2x2")
            HStack {
                TextField("Search features", text: $query).textFieldStyle(.roundedBorder).frame(maxWidth: 280)
                Spacer()
                Menu("Presets") {
                    Button("Essentials") { pendingPreset = ("Essentials", ModulePresets.essentials) }
                    Button("Developer") { pendingPreset = ("Developer", ModulePresets.developer) }
                    Button("Everything") { pendingPreset = ("Everything", ModulePresets.everything) }
                    Divider()
                    Button("Turn Everything Off") { pendingPreset = ("Nothing", []) }
                }
                .fixedSize()
            }
            let visibleCategories = ModuleCategory.allCases.filter { cat in registry.all.contains { $0.category == cat && matches($0) } }
            if visibleCategories.isEmpty {
                SettingsEmptyState(symbol: "magnifyingglass", title: "No features match “\(query)”", detail: "Try another word, such as “battery” or “window”.")
            }
            ForEach(visibleCategories) { cat in
                let mods = registry.all.filter { $0.category == cat && matches($0) }
                Text(cat.rawValue).font(.headline).padding(.top, 6).accessibilityAddTraits(.isHeader)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 250), spacing: 10)], spacing: 10) {
                    ForEach(mods, id: \.id) { m in FeatureCard(module: m) { nav.selection = "m:" + m.id } }
                }
            }
        }
        .confirmationDialog(pendingPreset.map { "Switch to the \($0.name) preset?" } ?? "",
                            isPresented: Binding(get: { pendingPreset != nil }, set: { if !$0 { pendingPreset = nil } }),
                            presenting: pendingPreset) { p in
            Button(p.ids.isEmpty ? "Turn Everything Off" : "Use \(p.name)", role: p.ids.isEmpty ? .destructive : nil) { registry.apply(preset: p.ids) }
        } message: { p in
            Text(p.ids.isEmpty ? "Every feature stops. Their settings are kept." : "\(p.ids.count) features will be installed; everything else is switched off. Settings are kept.")
        }
    }

    private func matches(_ m: NotchModule) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty || m.title.localizedCaseInsensitiveContains(q) || m.summary.localizedCaseInsensitiveContains(q)
    }
}

struct FeatureCard: View {
    let module: NotchModule
    var openPage: () -> Void = {}
    @ObservedObject var registry = ModuleRegistry.shared
    @State private var hover = false
    var body: some View {
        let on = registry.isEnabled(module.id)
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: module.symbol).font(.system(size: 15, weight: .semibold))
                .frame(width: 30, height: 30)
                .background(RoundedRectangle(cornerRadius: 8).fill(on ? Theme.accent.opacity(0.25) : Color.primary.opacity(0.06)))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(module.title).font(.system(size: 13, weight: .semibold))
                Text(module.summary).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                if !module.permissions.isEmpty {
                    Label(module.permissions.map { Permissions.title($0) }.joined(separator: " · "), systemImage: "lock")
                        .font(.system(size: 10)).foregroundStyle(.tertiary)
                }
            }
            Spacer(minLength: 0)
            VStack(alignment: .trailing, spacing: 6) {
                Toggle(module.title, isOn: Binding(get: { on }, set: { registry.setEnabled(module.id, $0) }))
                    .toggleStyle(.switch).labelsHidden().controlSize(.small)
                    .accessibilityLabel("Install \(module.title)")
                Button(action: openPage) { Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)) }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .opacity(hover ? 1 : 0.5)
                    .help("\(module.title) settings")
                    .accessibilityLabel("\(module.title) settings")
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(hover ? 0.07 : 0.04)))
        .contentShape(RoundedRectangle(cornerRadius: 10))
        .onHover { hover = $0 }
        .onTapGesture(count: 2, perform: openPage)
    }
}

// MARK: - Tabs

struct TabsSettings: View {
    @ObservedObject var registry = ModuleRegistry.shared
    @ObservedObject var settings = AppSettings.shared
    var body: some View {
        let tabs = registry.tabs
        let cap = ModuleRegistry.maxBarTabs
        VStack(alignment: .leading, spacing: 16) {
            SettingsHeader(title: "Notch tabs",
                           subtitle: "The first \(cap) tabs show in the floating bar under the open notch; the rest are in its “…” menu. Drag to reorder. Right-click the bar to keep the notch open or open a tab in a window.",
                           symbol: "rectangle.3.group")
            Toggle(isOn: $settings.hideEmptyTabs) {
                Text("Hide tabs with nothing to show")
                Text("For example Live Activities while nothing is running. Dashboard always shows; an open tab stays until you switch.")
            }
            .toggleStyle(.switch)
            if tabs.isEmpty {
                SettingsEmptyState(symbol: "rectangle.3.group", title: "No tabs yet", detail: "Install features with a notch tab in Features.")
            } else {
                List {
                    ForEach(Array(tabs.enumerated()), id: \.element.id) { i, m in
                        let inBar = i < cap
                        HStack {
                            Text("\(i + 1)").monospacedDigit().foregroundStyle(.tertiary).frame(width: 22, alignment: .trailing)
                            Label(m.title, systemImage: m.symbol).foregroundStyle(inBar ? .primary : .secondary)
                            Spacer()
                            if registry.isTabHidden(m) {
                                Text("Empty now · hidden").font(.caption).foregroundStyle(.secondary)
                            }
                            Text(inBar ? "In bar" : "In “…”").font(.caption).foregroundStyle(inBar ? Theme.accent : .secondary)
                            if inBar {
                                Button("Move to “…”") { registry.moveVisibleTab(m.id, to: tabs.count - 1) }
                                    .controlSize(.small).disabled(tabs.count <= cap)
                            } else {
                                Button("Pin to Bar") { registry.moveVisibleTab(m.id, to: cap - 1) }.controlSize(.small)
                            }
                            Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary).accessibilityHidden(true)
                        }
                        .overlay(alignment: .bottom) {
                            if i == cap - 1 && tabs.count > cap { Divider().offset(y: 5) }
                        }
                    }
                    .onMove { from, to in registry.moveVisibleTabs(from: from, to: to) }
                }
                .frame(minHeight: min(CGFloat(tabs.count) * 30 + 20, 560))
                HStack {
                    Spacer()
                    Button("Reset Order") { registry.resetTabOrder() }
                }
            }
        }
    }
}

// MARK: - Permissions

struct PermissionsSettings: View {
    @ObservedObject var registry = ModuleRegistry.shared
    @StateObject private var perms = PermissionStatusModel()

    var body: some View {
        let needed = Permissions.needed()
        let used = PermissionKind.allCases.filter { needed[$0] != nil }
        let unused = PermissionKind.allCases.filter { needed[$0] == nil }
        VStack(alignment: .leading, spacing: 16) {
            SettingsHeader(title: "Permissions", subtitle: "Every permission is optional. Here is who uses what.", symbol: "lock.shield")
            if used.isEmpty {
                Text("None of your installed features need a permission.").foregroundStyle(.secondary)
            } else {
                Text("Used by installed features").font(.headline)
                ForEach(used) { k in row(k, users: needed[k] ?? []) }
            }
            if !unused.isEmpty {
                Text("Not needed right now").font(.headline).padding(.top, 6)
                ForEach(unused) { k in row(k, users: []) }
            }
        }
        .onAppear { perms.watch(PermissionKind.allCases) }
        .onDisappear { perms.stop() }
    }

    private func row(_ k: PermissionKind, users: [String]) -> some View {
        let granted = perms.granted[k] ?? false
        return HStack(alignment: .top) {
            Image(systemName: granted ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(granted ? .green : .secondary)
                .accessibilityLabel(granted ? "Granted" : "Not granted")
            VStack(alignment: .leading, spacing: 2) {
                Text(Permissions.title(k)).font(.system(size: 13, weight: .semibold))
                Text(Permissions.explanation(k)).font(.system(size: 11)).foregroundStyle(.secondary)
                Text(users.isEmpty ? (granted ? "Not used by any installed feature — you can revoke it." : "Not needed")
                                   : "Used by: " + users.joined(separator: ", "))
                    .font(.system(size: 11)).foregroundStyle(users.isEmpty && granted ? .orange : .secondary)
            }
            Spacer()
            if !granted && !users.isEmpty { Button("Grant") { Permissions.request(k) } }
            else if granted && users.isEmpty { Button("Open System Settings") { Permissions.openSettings(k) } }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.04)))
    }
}

// MARK: - About

struct AboutView: View {
    @ObservedObject var nav: SettingsNav
    @ObservedObject var registry = ModuleRegistry.shared

    private var version: String {
        let info = Bundle.main.infoDictionary
        let v = info?["CFBundleShortVersionString"] as? String ?? "dev"
        let b = info?["CFBundleVersion"] as? String
        return b.map { "\(v) (\($0))" } ?? v
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage ?? NSImage()).resizable().frame(width: 64, height: 64).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Better Notch").font(.title.bold())
                    Text("Version \(version)").foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            Text("Your notch, plus a toolbox. Local-first: no account, no telemetry.")
            Text("\(registry.all.count) features available, \(registry.enabledIDs.count) installed, \(registry.tabs.count) notch tabs.")
                .foregroundStyle(.secondary)
            Text("macOS \(ProcessInfo.processInfo.operatingSystemVersionString)").font(.caption).foregroundStyle(.tertiary).textSelection(.enabled)
            HStack {
                Button("Welcome Tour…") { OnboardingWindow.show() }
                Button("Features") { nav.selection = "features" }
                Button("Permissions") { nav.selection = "permissions" }
            }
            .padding(.top, 4)
        }
    }
}
