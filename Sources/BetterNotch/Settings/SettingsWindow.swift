import AppKit
import SwiftUI

@MainActor
enum SettingsWindow {
    private static var window: NSWindow?
    private static let nav = SettingsNav()

    static func show(module: String?) {
        if let module { nav.selection = "m:" + module } else if nav.selection == nil { nav.selection = "features" }
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 600),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.title = "Better Notch"
            w.titlebarAppearsTransparent = true
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: SettingsRoot(nav: nav))
            w.center()
            w.setFrameAutosaveName("BetterNotchSettings")
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

final class SettingsNav: ObservableObject { @Published var selection: String? = "features" }

struct SettingsRoot: View {
    @ObservedObject var nav: SettingsNav
    @ObservedObject var registry = ModuleRegistry.shared

    var body: some View {
        NavigationSplitView {
            List(selection: $nav.selection) {
                Section {
                    Label("General", systemImage: "gearshape").tag("general")
                    Label("Features", systemImage: "square.grid.2x2").tag("features")
                    Label("Notch tabs", systemImage: "rectangle.3.group").tag("tabs")
                    Label("Permissions", systemImage: "lock.shield").tag("permissions")
                    Label("About", systemImage: "info.circle").tag("about")
                }
                Section("Installed") {
                    ForEach(registry.enabled.filter { $0.settingsView() != nil }, id: \.id) { m in
                        Label(m.title, systemImage: m.symbol).tag("m:" + m.id)
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 220)
        } detail: {
            ScrollView {
                detail.frame(maxWidth: .infinity, alignment: .topLeading).padding(24)
            }
        }
        .frame(minWidth: 760, minHeight: 520)
    }

    @ViewBuilder private var detail: some View {
        switch nav.selection ?? "features" {
        case "general": GeneralSettings()
        case "features": FeaturesHub()
        case "tabs": TabsSettings()
        case "permissions": PermissionsSettings()
        case "about": AboutView()
        case let s where s.hasPrefix("m:"):
            let id = String(s.dropFirst(2))
            if let m = registry.module(id) {
                VStack(alignment: .leading, spacing: 16) {
                    SettingsHeader(title: m.title, subtitle: m.summary, symbol: m.symbol)
                    m.settingsView()
                }
            }
        default: EmptyView()
        }
    }
}

struct SettingsHeader: View {
    let title: String
    let subtitle: String
    let symbol: String
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 20, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 40, height: 40).background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: AppSettings.shared.accentNSColor).gradient))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.title2.bold())
                Text(subtitle).foregroundStyle(.secondary)
            }
        }
        .padding(.bottom, 6)
    }
}

// MARK: - General

struct GeneralSettings: View {
    @ObservedObject var s = AppSettings.shared
    @State private var accent: Color = Color(nsColor: AppSettings.shared.accentNSColor)
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsHeader(title: "General", subtitle: "How the notch looks and behaves.", symbol: "gearshape")
            Form {
                Toggle("Launch at login", isOn: Binding(get: { s.launchAtLogin }, set: { s.launchAtLogin = $0 }))
                Picker("Show the notch on", selection: $s.displayMode) { ForEach(NotchDisplayMode.allCases) { Text($0.rawValue).tag($0) } }
                Picker("Open with", selection: $s.openTrigger) { ForEach(OpenTrigger.allCases) { Text($0.rawValue).tag($0) } }
                Slider(value: $s.hoverDelay, in: 0...1, step: 0.05) { Text("Hover delay \(String(format: "%.2f", s.hoverDelay))s") }
                Slider(value: $s.expandedWidth, in: 520...860, step: 10) { Text("Open width \(Int(s.expandedWidth))") }
                Slider(value: $s.simulatedNotchWidth, in: 120...260, step: 2) { Text("Simulated notch width \(Int(s.simulatedNotchWidth))") }
                    .onChange(of: s.simulatedNotchWidth) { NotificationCenter.default.post(name: .notchLayoutChanged, object: nil) }
                ColorPicker("Accent color", selection: $accent, supportsOpacity: false)
                    .onChange(of: accent) { s.accentHex = NSColor(accent).hexString }
                Toggle("Live activities beside the notch", isOn: $s.showLiveActivities)
                Toggle("Haptic feedback on open", isOn: $s.haptics)
                Toggle("Hide when an app is fullscreen", isOn: $s.hideInFullscreen)
            }
            .formStyle(.grouped)
            HStack {
                Button("Export settings…") { SettingsIO.export() }
                Button("Import settings…") { SettingsIO.importFile() }
            }
        }
    }
}

enum SettingsIO {
    @MainActor static func export() {
        let p = NSSavePanel()
        p.nameFieldStringValue = "BetterNotch-settings.plist"
        guard p.runModal() == .OK, let url = p.url else { return }
        let dict = UserDefaults.standard.dictionaryRepresentation().filter { $0.key.hasPrefix("core.") || $0.key.hasPrefix("module.") }
        (dict as NSDictionary).write(to: url, atomically: true)
    }
    @MainActor static func importFile() {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.propertyList]
        guard p.runModal() == .OK, let url = p.url, let d = NSDictionary(contentsOf: url) as? [String: Any] else { return }
        for (k, v) in d where k.hasPrefix("core.") || k.hasPrefix("module.") { UserDefaults.standard.set(v, forKey: k) }
        let a = NSAlert(); a.messageText = "Settings imported. Restart Better Notch to apply everything."; a.runModal()
    }
}

// MARK: - Features hub

struct FeaturesHub: View {
    @ObservedObject var registry = ModuleRegistry.shared
    @State private var query = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsHeader(title: "Features", subtitle: "Install only what you use. Uninstalled features never load.", symbol: "square.grid.2x2")
            HStack {
                TextField("Search features", text: $query).textFieldStyle(.roundedBorder).frame(maxWidth: 280)
                Spacer()
                Menu("Presets") {
                    Button("Essentials") { preset(["dashboard", "media", "calendar", "shelf", "dropactions", "hud", "battery", "weather", "clipboard"]) }
                    Button("Developer") { preset(["dashboard", "media", "aiagents", "codehosting", "system", "clipboard", "ports", "shelf", "dropactions", "commandbar", "scratchpad"]) }
                    Button("Everything") { preset(registry.all.map(\.id)) }
                    Button("Nothing") { preset([]) }
                }
                .fixedSize()
            }
            ForEach(ModuleCategory.allCases) { cat in
                let mods = registry.all.filter { $0.category == cat && matches($0) }
                if !mods.isEmpty {
                    Text(cat.rawValue).font(.headline).padding(.top, 6)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 250), spacing: 10)], spacing: 10) {
                        ForEach(mods, id: \.id) { m in FeatureCard(module: m) }
                    }
                }
            }
        }
    }

    private func matches(_ m: NotchModule) -> Bool {
        query.isEmpty || m.title.localizedCaseInsensitiveContains(query) || m.summary.localizedCaseInsensitiveContains(query)
    }

    private func preset(_ ids: [String]) {
        for m in registry.all { registry.setEnabled(m.id, ids.contains(m.id)) }
    }
}

struct FeatureCard: View {
    let module: NotchModule
    @ObservedObject var registry = ModuleRegistry.shared
    var body: some View {
        let on = registry.isEnabled(module.id)
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: module.symbol).font(.system(size: 15, weight: .semibold))
                .frame(width: 30, height: 30)
                .background(RoundedRectangle(cornerRadius: 8).fill(on ? Color(nsColor: AppSettings.shared.accentNSColor).opacity(0.25) : Color.primary.opacity(0.06)))
            VStack(alignment: .leading, spacing: 3) {
                Text(module.title).font(.system(size: 13, weight: .semibold))
                Text(module.summary).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                if !module.permissions.isEmpty {
                    Text(module.permissions.map { Permissions.title($0) }.joined(separator: " · ")).font(.system(size: 10)).foregroundStyle(.tertiary)
                }
            }
            Spacer(minLength: 0)
            Toggle("", isOn: Binding(get: { on }, set: { registry.setEnabled(module.id, $0) })).toggleStyle(.switch).labelsHidden().controlSize(.small)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.04)))
    }
}

// MARK: - Tabs

struct TabsSettings: View {
    @ObservedObject var registry = ModuleRegistry.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsHeader(title: "Notch tabs", subtitle: "Drag to reorder the tabs in the open notch.", symbol: "rectangle.3.group")
            List {
                ForEach(registry.tabOrder.compactMap { registry.module($0) }.filter { $0.hasNotchTab && registry.isEnabled($0.id) }, id: \.id) { m in
                    Label(m.title, systemImage: m.symbol)
                }
                .onMove { from, to in
                    // map filtered indices back onto full order
                    let visible = registry.tabOrder.filter { id in registry.module(id).map { $0.hasNotchTab && registry.isEnabled(id) } ?? false }
                    var v = visible; v.move(fromOffsets: from, toOffset: to)
                    var it = v.makeIterator()
                    registry.tabOrder = registry.tabOrder.map { visible.contains($0) ? it.next()! : $0 }
                    UserDefaults.standard.set(registry.tabOrder, forKey: "core.tabOrder")
                }
            }
            .frame(minHeight: 320)
        }
    }
}

// MARK: - Permissions

struct PermissionsSettings: View {
    @State private var refresh = 0
    var body: some View {
        let needed = Permissions.needed()
        VStack(alignment: .leading, spacing: 16) {
            SettingsHeader(title: "Permissions", subtitle: "Every permission is optional. Here is who uses what.", symbol: "lock.shield")
            ForEach(PermissionKind.allCases) { k in
                let users = needed[k] ?? []
                let granted = Permissions.isGranted(k)
                HStack(alignment: .top) {
                    Image(systemName: granted ? "checkmark.circle.fill" : "circle").foregroundStyle(granted ? .green : .secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(Permissions.title(k)).font(.system(size: 13, weight: .semibold))
                        Text(Permissions.explanation(k)).font(.system(size: 11)).foregroundStyle(.secondary)
                        Text(users.isEmpty ? (granted ? "Not used by any installed feature — you can revoke it." : "Not needed") : "Used by: " + users.joined(separator: ", "))
                            .font(.system(size: 11)).foregroundStyle(users.isEmpty && granted ? .orange : .secondary)
                    }
                    Spacer()
                    if !granted && !users.isEmpty { Button("Grant") { Permissions.request(k) } }
                    else if granted && users.isEmpty { Button("Open Settings") { Permissions.request(k) } }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.04)))
            }
            Button("Refresh") { refresh += 1 }
        }
        .id(refresh)
    }
}

struct AboutView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsHeader(title: "Better Notch", subtitle: "Your notch, plus a toolbox. Local-first: no account, no telemetry.", symbol: "capsule.portrait.tophalf.filled")
            Text("Version \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev")")
            Text("\(ModuleRegistry.shared.all.count) features available, \(ModuleRegistry.shared.enabled.count) installed.").foregroundStyle(.secondary)
        }
    }
}
