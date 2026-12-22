import AppKit
import Combine
import SwiftUI

// MARK: - Window

@MainActor
enum SettingsWindow {
    private static var window: NSWindow?
    private static let nav = SettingsNav()
    private static let closeObserver = SettingsWindowCloseObserver()

    /// Opens Settings on a module's page (nil = keep the current page, default General).
    static func show(module: String?) {
        if let module, ModuleRegistry.shared.module(module) != nil { nav.selection = "m:" + module }
        else if nav.selection == nil { nav.selection = "general" }
        present()
    }

    /// Opens Settings on a fixed page: "general", "notch", "tabs", "activities", "permissions", "about",
    /// "features" or "m:<id>".
    static func show(page: String) {
        nav.selection = page.isEmpty ? "general" : page
        present()
    }

    private static func present() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 940, height: 660),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.title = "Better Notch"
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.toolbarStyle = .unified
            w.isReleasedWhenClosed = false
            w.minSize = NSSize(width: 820, height: 560)
            w.tabbingMode = .disallowed
            w.contentView = NSHostingView(rootView: SettingsRoot(nav: nav))
            w.setFrameAutosaveName("BetterNotchSettings")
            if !w.setFrameUsingName("BetterNotchSettings") { w.center() }
            w.delegate = closeObserver
            window = w
        }
        Notch.collapse()
        AppPresence.settingsOpen = true // Dock icon + app menu while Settings is open
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

/// Drops the Dock icon again when Settings closes (unless "Always show in Dock" is on).
@MainActor
final class SettingsWindowCloseObserver: NSObject, NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        AppPresence.settingsOpen = false
    }
}

@MainActor
final class SettingsNav: ObservableObject { @Published var selection: String? = "general" }

// MARK: - Look

/// Shared visual language for the Settings window.
enum SettingsStyle {
    static let contentWidth: CGFloat = 640
    static let cardRadius: CGFloat = 12

    static func color(for c: ModuleCategory) -> Color {
        switch c {
        case .notch: return .indigo
        case .media: return .pink
        case .productivity: return .orange
        case .system: return Color(red: 0.45, green: 0.48, blue: 0.55)
        case .windows: return .teal
        case .files: return .blue
        case .dev: return .purple
        case .utilities: return .green
        }
    }

    static func pageColor(_ page: String) -> Color {
        switch page {
        case "general": return Color(red: 0.45, green: 0.48, blue: 0.55)
        case "notch": return Color(red: 0.22, green: 0.22, blue: 0.27)
        case "tabs": return .indigo
        case "activities": return .orange
        case "permissions": return .blue
        case "about": return Color(red: 0.45, green: 0.48, blue: 0.55)
        default: return Theme.accent
        }
    }
}

/// Coloured rounded-square icon (System Settings style).
struct SettingsIconTile: View {
    let symbol: String
    let color: Color
    var size: CGFloat = 20
    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.52, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(
                RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                    .fill(LinearGradient(colors: [color.opacity(0.95), color.opacity(0.75)], startPoint: .top, endPoint: .bottom))
            )
            .overlay(RoundedRectangle(cornerRadius: size * 0.26, style: .continuous).strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5))
            .accessibilityHidden(true)
    }
}

/// Page container: subtle background, centred column of `contentWidth`, scrolls.
struct SettingsPage<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) { content }
                .frame(maxWidth: SettingsStyle.contentWidth, alignment: .topLeading)
                .padding(.horizontal, 28)
                .padding(.top, 20)
                .padding(.bottom, 32)
                .frame(maxWidth: .infinity)
        }
        .background(SettingsBackground())
        // Forms inside a page (including every module's settingsView) share this look.
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .tint(Theme.accent)
    }
}

struct SettingsBackground: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        ZStack(alignment: .top) {
            Color(nsColor: .windowBackgroundColor)
            LinearGradient(colors: [Theme.accent.opacity(scheme == .dark ? 0.08 : 0.05), .clear], startPoint: .top, endPoint: .bottom)
                .frame(height: 220)
        }
        .ignoresSafeArea()
    }
}

/// Hero header: big icon tile, title, subtitle; optional trailing accessory.
struct SettingsHeader<Accessory: View>: View {
    let title: String
    let subtitle: String
    let symbol: String
    var color: Color = Theme.accent
    @ViewBuilder var accessory: Accessory

    init(title: String, subtitle: String, symbol: String, color: Color = Theme.accent, @ViewBuilder accessory: () -> Accessory = { EmptyView() }) {
        self.title = title; self.subtitle = subtitle; self.symbol = symbol; self.color = color; self.accessory = accessory()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            SettingsIconTile(symbol: symbol, color: color, size: 52)
                .shadow(color: color.opacity(0.35), radius: 10, y: 4)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 24, weight: .bold)).accessibilityAddTraits(.isHeader)
                Text(subtitle).font(.system(size: 13)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            accessory
        }
        .padding(.bottom, 4)
    }
}

/// Rounded card surface for custom (non-Form) content.
struct SettingsCard<Content: View>: View {
    var padding: CGFloat = 14
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: SettingsStyle.cardRadius, style: .continuous).fill(Color.primary.opacity(0.045)))
            .overlay(RoundedRectangle(cornerRadius: SettingsStyle.cardRadius, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
    }
}

struct SettingsSectionTitle: View {
    let text: String
    var body: some View {
        Text(text).font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
            .padding(.top, 6).padding(.leading, 2)
            .accessibilityAddTraits(.isHeader)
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

// MARK: - Root

struct SettingsRoot: View {
    @ObservedObject var nav: SettingsNav
    @ObservedObject var registry = ModuleRegistry.shared
    @State private var search = ""

    private struct Page: Identifiable { let id: String; let title: String; let symbol: String }
    private let pages: [Page] = [
        Page(id: "general", title: "General", symbol: "gearshape.fill"),
        Page(id: "notch", title: "Notch", symbol: "rectangle.topthird.inset.filled"),
        Page(id: "tabs", title: "Tabs", symbol: "rectangle.3.group.fill"),
        Page(id: "activities", title: "Live Activities", symbol: "bolt.fill"),
        Page(id: "permissions", title: "Permissions", symbol: "hand.raised.fill"),
        Page(id: "about", title: "About", symbol: "info.circle.fill"),
    ]

    private var query: String { search.trimmingCharacters(in: .whitespaces) }

    private func matches(_ m: NotchModule) -> Bool {
        query.isEmpty || m.title.localizedCaseInsensitiveContains(query) || m.summary.localizedCaseInsensitiveContains(query)
            || m.category.rawValue.localizedCaseInsensitiveContains(query)
    }

    private func installed(in c: ModuleCategory) -> [NotchModule] {
        registry.enabled.filter { $0.category == c && $0.id != "liveactivities" && matches($0) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    private var available: [NotchModule] {
        guard !query.isEmpty else { return [] }
        return registry.all.filter { !registry.isEnabled($0.id) && matches($0) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $nav.selection) {
                let visiblePages = pages.filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) }
                if !visiblePages.isEmpty {
                    Section {
                        ForEach(visiblePages) { p in
                            sidebarRow(p.title, symbol: p.symbol, color: SettingsStyle.pageColor(p.id)).tag(p.id)
                        }
                    }
                }
                Section {
                    sidebarRow("All Features", symbol: "square.grid.2x2.fill", color: Theme.accent,
                               badge: "\(registry.enabledIDs.count)").tag("features")
                }
                ForEach(ModuleCategory.allCases) { c in
                    let mods = installed(in: c)
                    if !mods.isEmpty {
                        Section(c.rawValue) {
                            ForEach(mods, id: \.id) { m in
                                sidebarRow(m.title, symbol: m.symbol, color: SettingsStyle.color(for: m.category)).tag("m:" + m.id)
                            }
                        }
                    }
                }
                if !available.isEmpty {
                    Section("Not installed") {
                        ForEach(available, id: \.id) { m in
                            sidebarRow(m.title, symbol: m.symbol, color: .gray).opacity(0.7).tag("m:" + m.id)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .searchable(text: $search, placement: .sidebar, prompt: "Search settings and features")
            .navigationSplitViewColumnWidth(min: 210, ideal: 240, max: 300)
        } detail: {
            detail
                .id(nav.selection ?? "general")
                .transition(.opacity)
                .animation(.easeOut(duration: 0.15), value: nav.selection)
                .navigationTitle(detailTitle)
        }
        .frame(minWidth: 820, minHeight: 560)
        .tint(Theme.accent)
    }

    private func sidebarRow(_ title: String, symbol: String, color: Color, badge: String? = nil) -> some View {
        HStack(spacing: 9) {
            SettingsIconTile(symbol: symbol, color: color)
            Text(title).lineLimit(1)
            Spacer(minLength: 0)
            if let badge { Text(badge).font(.caption).monospacedDigit().foregroundStyle(.secondary) }
        }
        .padding(.vertical, 1)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title)
    }

    private var detailTitle: String {
        let sel = nav.selection ?? "general"
        if sel.hasPrefix("m:") { return registry.module(String(sel.dropFirst(2)))?.title ?? "Better Notch" }
        return pages.first { $0.id == sel }?.title ?? (sel == "features" ? "Features" : "Better Notch")
    }

    @ViewBuilder private var detail: some View {
        switch nav.selection ?? "general" {
        case "general": GeneralSettings()
        case "notch": NotchBehaviorSettings()
        case "features": FeaturesHub(nav: nav)
        case "tabs": TabsSettings()
        case "activities":
            if let m = registry.module("liveactivities") { ModuleSettingsPage(module: m) }
        case "permissions": PermissionsSettings()
        case "about": AboutView(nav: nav)
        case let s where s.hasPrefix("m:"):
            if let m = registry.module(String(s.dropFirst(2))) { ModuleSettingsPage(module: m) }
            else {
                SettingsPage { SettingsEmptyState(symbol: "questionmark.square.dashed", title: "Feature not found", detail: "It may have been removed in this version.") }
            }
        default: GeneralSettings()
        }
    }
}

// MARK: - Module page

struct ModuleSettingsPage: View {
    let module: NotchModule
    @ObservedObject var registry = ModuleRegistry.shared
    @StateObject private var perms = PermissionStatusModel()

    var body: some View {
        let on = registry.isEnabled(module.id)
        let color = SettingsStyle.color(for: module.category)
        SettingsPage {
            SettingsHeader(title: module.title, subtitle: module.summary, symbol: module.symbol, color: color) {
                Toggle("Enabled", isOn: Binding(get: { on }, set: { registry.setEnabled(module.id, $0) }))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .accessibilityLabel("Install \(module.title)")
            }
            HStack(spacing: 8) {
                Text(module.category.rawValue)
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Capsule().fill(color.opacity(0.16)))
                    .foregroundStyle(color)
                Text(on ? "Installed" : "Not installed").font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                if on && module.hasNotchTab {
                    Button { Notch.open(tab: module.id) } label: { Label("Show in Notch", systemImage: "rectangle.topthird.inset.filled") }
                        .buttonStyle(.borderedProminent)
                    Button { ModuleWindow.open(module) } label: { Label("Open", systemImage: "macwindow") }
                        .buttonStyle(.bordered)
                        .help("Open \(module.title) in its own window")
                }
            }
            .controlSize(.small)
            .buttonBorderShape(.capsule)

            if !module.permissions.isEmpty {
                SettingsSectionTitle(text: "Permissions")
                SettingsCard(padding: 4) {
                    VStack(spacing: 0) {
                        ForEach(Array(module.permissions.enumerated()), id: \.element) { i, k in
                            if i > 0 { Divider().padding(.leading, 34) }
                            PermissionRow(kind: k, granted: perms.granted[k] ?? false, users: nil)
                        }
                    }
                }
            }
            if !on {
                SettingsCard {
                    Label("This feature is not installed. It does not run and uses no resources until you switch it on.", systemImage: "moon.zzz")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            if let view = module.settingsView() {
                view.disabled(!on).opacity(on ? 1 : 0.55)
                    .padding(.horizontal, -20) // grouped Forms carry their own inset; align with the header
            } else if on {
                Text("This feature has no settings.").font(.callout).foregroundStyle(.secondary)
            }
        }
        .onAppear { perms.watch(module.permissions) }
        .onDisappear { perms.stop() }
    }
}

/// One permission: status dot, name, explanation, who uses it, one-click action.
struct PermissionRow: View {
    let kind: PermissionKind
    let granted: Bool
    /// nil = don't show the "used by" line.
    let users: [String]?
    var body: some View {
        let unusedGrant = granted && (users?.isEmpty ?? false)
        HStack(alignment: .top, spacing: 12) {
            Circle()
                .fill(granted ? Color.green : ((users?.isEmpty ?? false) ? Color.secondary.opacity(0.5) : Color.orange))
                .frame(width: 9, height: 9)
                .padding(.top, 5)
                .padding(.leading, 8)
                .accessibilityLabel(granted ? "Granted" : "Not granted")
            VStack(alignment: .leading, spacing: 2) {
                Text(Permissions.title(kind)).font(.system(size: 13, weight: .semibold))
                Text(Permissions.explanation(kind)).font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let users {
                    Text(users.isEmpty ? (granted ? "Not used by any installed feature — you can revoke it." : "Not needed right now")
                                       : "Used by " + users.joined(separator: ", "))
                        .font(.system(size: 11)).foregroundStyle(unusedGrant ? Color.orange : Color.secondary)
                }
            }
            Spacer(minLength: 8)
            if !granted && !(users?.isEmpty ?? false) {
                Button("Grant") { Permissions.request(kind) }
                    .buttonStyle(.borderedProminent).controlSize(.small).buttonBorderShape(.capsule)
                    .accessibilityLabel("Grant \(Permissions.title(kind))")
            } else if granted {
                Button("Open System Settings") { Permissions.openSettings(kind) }
                    .buttonStyle(.bordered).controlSize(.small).buttonBorderShape(.capsule)
            }
        }
        .padding(.vertical, 10).padding(.trailing, 10)
    }
}

// MARK: - General

struct GeneralSettings: View {
    @ObservedObject var s = AppSettings.shared
    @State private var confirmReset = false

    var body: some View {
        SettingsPage {
            SettingsHeader(title: "General", subtitle: "Startup, Dock, appearance and backups.", symbol: "gearshape.fill",
                           color: SettingsStyle.pageColor("general"))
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
                    Toggle(isOn: $s.alwaysShowInDock) {
                        Text("Always show in Dock")
                        Text("Otherwise the Dock icon appears only while this window is open. Right-click it → Options → Keep in Dock to pin it.")
                    }
                }
                Section("Appearance") {
                    LabeledContent("Accent color") {
                        HStack {
                            if s.accentHex.uppercased() != AppSettings.defaultAccentHex {
                                Button("Reset") { s.accentHex = AppSettings.defaultAccentHex }.controlSize(.small)
                            }
                            ColorPicker("Accent color", selection: Binding(
                                get: { Color(nsColor: s.accentNSColor) },
                                set: { s.accentHex = NSColor($0).hexString }), supportsOpacity: false)
                                .labelsHidden()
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
                        Button("Restore Defaults…", role: .destructive) { confirmReset = true }
                    }
                } header: {
                    Text("Backup")
                } footer: {
                    Text("Exports never include API keys, tokens or passwords.").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, -20)
        }
        .confirmationDialog("Restore the default look and behavior?", isPresented: $confirmReset) {
            Button("Restore Defaults", role: .destructive) { s.resetToDefaults() }
        } message: {
            Text("Installed features and their settings stay as they are.")
        }
    }
}

// MARK: - Notch

struct NotchBehaviorSettings: View {
    @ObservedObject var s = AppSettings.shared

    private var hasPhysicalNotch: Bool { NSScreen.screens.contains { $0.safeAreaInsets.top > 0 } }
    private var autoWidth: CGFloat { NotchApp.primaryScreen().map(AppSettings.autoPanelWidth(for:)) ?? 700 }

    var body: some View {
        SettingsPage {
            SettingsHeader(title: "Notch", subtitle: "Where the notch appears, how it opens and how big it gets.",
                           symbol: "rectangle.topthird.inset.filled", color: SettingsStyle.pageColor("notch"))
            Form {
                Section("Display & opening") {
                    Picker("Show the notch on", selection: $s.displayMode) { ForEach(NotchDisplayMode.allCases) { Text($0.rawValue).tag($0) } }
                    Picker("Open with", selection: $s.openTrigger) { ForEach(OpenTrigger.allCases) { Text($0.rawValue).tag($0) } }
                    LabeledContent("Hover delay") {
                        HStack {
                            Slider(value: $s.hoverDelay, in: 0...1, step: 0.05).frame(maxWidth: 200)
                            Text(String(format: "%.2f s", s.hoverDelay)).monospacedDigit().frame(width: 52, alignment: .trailing)
                        }
                    }
                    .disabled(s.openTrigger != .hover)
                    Toggle(isOn: $s.stayOpen) {
                        Text("Keep the open notch open until I close it")
                        Text("Closes with Esc, a click outside or the collapse button. Right-click the tab bar to keep it open just once.")
                    }
                    LabeledContent("Toggle the notch") {
                        ShortcutRecorder(key: AppDelegate.toggleShortcutKey) { _ in
                            NotificationCenter.default.post(name: .notchToggleShortcutChanged, object: nil)
                        }
                    }
                }
                Section("Size") {
                    LabeledContent {
                        HStack {
                            Toggle("Auto", isOn: $s.autoWidth).toggleStyle(.checkbox)
                            Slider(value: $s.expandedWidth, in: 600...1000, step: 10).frame(maxWidth: 170).disabled(s.autoWidth)
                            Text(s.autoWidth ? "\(Int(autoWidth)) pt" : "\(Int(s.expandedWidth)) pt").monospacedDigit().frame(width: 52, alignment: .trailing)
                                .foregroundStyle(s.autoWidth ? .secondary : .primary)
                        }
                    } label: {
                        Text("Open width")
                        Text("Auto follows the display: about half its width (700–1000 pt).")
                    }
                    LabeledContent {
                        HStack {
                            Slider(value: $s.simulatedNotchWidth, in: 120...260, step: 2).frame(maxWidth: 200)
                            Text("\(Int(s.simulatedNotchWidth)) pt").monospacedDigit().frame(width: 52, alignment: .trailing)
                        }
                    } label: {
                        Text("Simulated notch width")
                        Text(hasPhysicalNotch ? "Used on displays without a notch." : "This Mac has no notch; this sets the open panel's top area.")
                    }
                    Toggle("Compact tab bar (fit more icons under the notch)", isOn: $s.compactTabs)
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
                Section("Live activities") {
                    LabeledContent("Show beside the notch") {
                        HStack {
                            Button("Manage…") { SettingsWindow.show(page: "activities") }.controlSize(.small)
                            Toggle("Show beside the notch", isOn: $s.showLiveActivities).labelsHidden().toggleStyle(.switch)
                        }
                    }
                }
            }
            .padding(.horizontal, -20)
        }
    }
}

// MARK: - Features hub

struct FeaturesHub: View {
    @ObservedObject var nav: SettingsNav
    @ObservedObject var registry = ModuleRegistry.shared
    @State private var query = ""
    @State private var category: ModuleCategory?
    @State private var pendingPreset: (name: String, ids: [String])?

    var body: some View {
        SettingsPage {
            SettingsHeader(title: "Features",
                           subtitle: "Install only what you use. Uninstalled features never load. \(registry.enabledIDs.count) of \(registry.all.count) installed.",
                           symbol: "square.grid.2x2.fill") {
                Menu("Presets") {
                    Button("Essentials") { pendingPreset = ("Essentials", ModulePresets.essentials) }
                    Button("Developer") { pendingPreset = ("Developer", ModulePresets.developer) }
                    Button("Everything") { pendingPreset = ("Everything", ModulePresets.everything) }
                    Divider()
                    Button("Turn Everything Off") { pendingPreset = ("Nothing", []) }
                }
                .fixedSize()
            }
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Filter features", text: $query).textFieldStyle(.plain)
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                            .buttonStyle(.plain).accessibilityLabel("Clear filter")
                    }
                }
                .padding(.horizontal, 10).frame(height: 28)
                .background(Capsule().fill(Color.primary.opacity(0.06)))
                .frame(maxWidth: 260)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        filterChip("All", selected: category == nil) { category = nil }
                        ForEach(ModuleCategory.allCases) { c in
                            filterChip(c.rawValue, selected: category == c) { category = (category == c ? nil : c) }
                        }
                    }
                }
            }
            let visibleCategories = ModuleCategory.allCases.filter { cat in registry.all.contains { $0.category == cat && matches($0) } }
            if visibleCategories.isEmpty {
                SettingsEmptyState(symbol: "magnifyingglass", title: "No features match", detail: "Try another word, such as “battery” or “window”.")
            }
            ForEach(visibleCategories) { cat in
                let mods = registry.all.filter { $0.category == cat && matches($0) }
                HStack(spacing: 8) {
                    SettingsIconTile(symbol: "circle.grid.2x2.fill", color: SettingsStyle.color(for: cat), size: 18)
                    Text(cat.rawValue).font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
                }
                .padding(.top, 6)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 280), spacing: 10)], spacing: 10) {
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

    private func filterChip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 10).frame(height: 24)
                .background(Capsule().fill(selected ? Theme.accent : Color.primary.opacity(0.06)))
                .foregroundStyle(selected ? Theme.onAccent : Color.primary)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func matches(_ m: NotchModule) -> Bool {
        if let category, m.category != category { return false }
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
        HStack(alignment: .top, spacing: 12) {
            SettingsIconTile(symbol: module.symbol, color: on ? SettingsStyle.color(for: module.category) : .gray, size: 34)
            VStack(alignment: .leading, spacing: 3) {
                Text(module.title).font(.system(size: 13, weight: .semibold))
                Text(module.summary).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                if !module.permissions.isEmpty {
                    Label(module.permissions.map { Permissions.title($0) }.joined(separator: " · "), systemImage: "lock")
                        .font(.system(size: 10)).foregroundStyle(.tertiary)
                }
            }
            Spacer(minLength: 0)
            VStack(alignment: .trailing, spacing: 8) {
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
        .padding(12)
        .background(RoundedRectangle(cornerRadius: SettingsStyle.cardRadius, style: .continuous).fill(Color.primary.opacity(hover ? 0.075 : 0.045)))
        .overlay(RoundedRectangle(cornerRadius: SettingsStyle.cardRadius, style: .continuous)
            .strokeBorder(on ? SettingsStyle.color(for: module.category).opacity(0.35) : Color.primary.opacity(0.08), lineWidth: on ? 1 : 0.5))
        .contentShape(RoundedRectangle(cornerRadius: SettingsStyle.cardRadius, style: .continuous))
        .onHover { hover = $0 }
        .onTapGesture(count: 2, perform: openPage)
        .animation(.easeOut(duration: 0.12), value: hover)
    }
}

// MARK: - Tabs

struct TabsSettings: View {
    @ObservedObject var registry = ModuleRegistry.shared
    @ObservedObject var settings = AppSettings.shared
    var body: some View {
        let tabs = registry.tabs
        let cap = ModuleRegistry.maxBarTabs
        SettingsPage {
            SettingsHeader(title: "Tabs",
                           subtitle: "The first \(cap) tabs show in the floating bar under the open notch; the rest are in its “…” menu. Drag to reorder.",
                           symbol: "rectangle.3.group.fill", color: SettingsStyle.pageColor("tabs"))
            SettingsCard {
                Toggle(isOn: $settings.hideEmptyTabs) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Hide tabs with nothing to show")
                        Text("For example Live Activities while nothing is running. Dashboard always shows; an open tab stays until you switch.")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.switch)
            }
            if tabs.isEmpty {
                SettingsEmptyState(symbol: "rectangle.3.group", title: "No tabs yet", detail: "Install features with a notch tab in Features.")
            } else {
                List {
                    ForEach(Array(tabs.enumerated()), id: \.element.id) { i, m in
                        let inBar = i < cap
                        HStack(spacing: 10) {
                            Text("\(i + 1)").monospacedDigit().foregroundStyle(.tertiary).frame(width: 22, alignment: .trailing)
                            SettingsIconTile(symbol: m.symbol, color: inBar ? SettingsStyle.color(for: m.category) : .gray)
                            Text(m.title).foregroundStyle(inBar ? .primary : .secondary)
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
                        .padding(.vertical, 2)
                        .overlay(alignment: .bottom) {
                            if i == cap - 1 && tabs.count > cap { Divider().offset(y: 6) }
                        }
                    }
                    .onMove { from, to in registry.moveVisibleTabs(from: from, to: to) }
                }
                .scrollContentBackground(.hidden)
                .background(RoundedRectangle(cornerRadius: SettingsStyle.cardRadius, style: .continuous).fill(Color.primary.opacity(0.045)))
                .clipShape(RoundedRectangle(cornerRadius: SettingsStyle.cardRadius, style: .continuous))
                .frame(minHeight: min(CGFloat(tabs.count) * 34 + 16, 620))
                HStack {
                    Text("Right-click the bar in the notch to keep it open or open a tab in a window.")
                        .font(.caption).foregroundStyle(.secondary)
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
        SettingsPage {
            SettingsHeader(title: "Permissions", subtitle: "Every permission is optional. Here is who uses what.", symbol: "hand.raised.fill",
                           color: SettingsStyle.pageColor("permissions"))
            if used.isEmpty {
                SettingsCard { Text("None of your installed features need a permission.").foregroundStyle(.secondary) }
            } else {
                SettingsSectionTitle(text: "Used by installed features")
                card(used, needed: needed)
            }
            if !unused.isEmpty {
                SettingsSectionTitle(text: "Not needed right now")
                card(unused, needed: needed)
            }
        }
        .onAppear { perms.watch(PermissionKind.allCases) }
        .onDisappear { perms.stop() }
    }

    private func card(_ kinds: [PermissionKind], needed: [PermissionKind: [String]]) -> some View {
        SettingsCard(padding: 4) {
            VStack(spacing: 0) {
                ForEach(Array(kinds.enumerated()), id: \.element) { i, k in
                    if i > 0 { Divider().padding(.leading, 34) }
                    PermissionRow(kind: k, granted: perms.granted[k] ?? false, users: needed[k] ?? [])
                }
            }
        }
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
        SettingsPage {
            VStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage ?? NSImage()).resizable().frame(width: 96, height: 96)
                    .shadow(color: .black.opacity(0.25), radius: 12, y: 6)
                    .accessibilityHidden(true)
                Text("Better Notch").font(.system(size: 28, weight: .bold))
                Text("Version \(version)").foregroundStyle(.secondary).textSelection(.enabled)
                Text("Your notch, plus a toolbox. Local-first: no account, no telemetry.")
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 20)
            SettingsCard {
                HStack(spacing: 0) {
                    stat("\(registry.all.count)", "features")
                    Divider().frame(height: 30)
                    stat("\(registry.enabledIDs.count)", "installed")
                    Divider().frame(height: 30)
                    stat("\(registry.tabs.count)", "notch tabs")
                }
            }
            HStack {
                Button("Welcome Tour…") { OnboardingWindow.show() }
                Button("Features") { nav.selection = "features" }
                Button("Permissions") { nav.selection = "permissions" }
            }
            .buttonBorderShape(.capsule)
            .frame(maxWidth: .infinity)
            Text("macOS \(ProcessInfo.processInfo.operatingSystemVersionString)").font(.caption).foregroundStyle(.tertiary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity)
        }
    }

    private func stat(_ value: String, _ label: String) -> some View {
        VStack(spacing: 2) {
            Text(value).font(.system(size: 20, weight: .bold)).monospacedDigit()
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}
