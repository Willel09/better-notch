import AppKit
import SwiftUI
import ServiceManagement

enum NotchDisplayMode: String, CaseIterable, Identifiable {
    case builtIn = "Built-in display"
    case main = "Main display"
    case all = "All displays"
    var id: String { rawValue }
}

enum OpenTrigger: String, CaseIterable, Identifiable {
    case hover = "Hover"
    case click = "Click"
    var id: String { rawValue }
}

@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    // `willSet` publishes so every open view (notch, settings) re-renders on change.
    @AppStorage("core.displayMode") var displayMode: NotchDisplayMode = .builtIn { willSet { objectWillChange.send() } didSet { layoutChanged() } }
    @AppStorage("core.openTrigger") var openTrigger: OpenTrigger = .hover { willSet { objectWillChange.send() } }
    @AppStorage("core.hoverDelay") var hoverDelay: Double = 0.15 { willSet { objectWillChange.send() } }
    @AppStorage("core.expandedWidth") var expandedWidth: Double = 820 { willSet { objectWillChange.send() } }
    /// Panel width follows the display (≈54% of its width, 700…1000pt). Off = `expandedWidth`.
    @AppStorage("core.expandedWidthAuto") var autoWidth: Bool = true { willSet { objectWillChange.send() } }
    @AppStorage("core.accentHex") var accentHex: String = AppSettings.defaultAccentHex { willSet { objectWillChange.send() } }
    @AppStorage("core.haptics") var haptics: Bool = true { willSet { objectWillChange.send() } }
    @AppStorage("core.showLiveActivities") var showLiveActivities: Bool = true { willSet { objectWillChange.send() } }
    @AppStorage("core.hideInFullscreen") var hideInFullscreen: Bool = true { willSet { objectWillChange.send() } didSet { FullscreenWatcher.shared.refresh() } }
    @AppStorage("core.lastTab") var lastTab: String = "dashboard"
    @AppStorage("core.simulatedNotchWidth") var simulatedNotchWidth: Double = 190 { willSet { objectWillChange.send() } didSet { layoutChanged() } }
    /// Open notch stays open when the pointer leaves (closes with Esc, a click outside or the collapse button).
    @AppStorage("core.stayOpen") var stayOpen: Bool = false { willSet { objectWillChange.send() } }
    /// Hide notch tabs whose module reports `tabIsEmpty` (Dashboard never hides).
    @AppStorage("core.hideEmptyTabs") var hideEmptyTabs: Bool = true { willSet { objectWillChange.send() } }
    // Displays without a hardware notch: nothing is drawn while collapsed; a two-finger swipe down
    // at the top centre opens the panel. Hover / click opening and a live-activity pill are opt-in.
    @AppStorage("core.noNotch.hoverOpen") var noNotchHoverOpen: Bool = false { willSet { objectWillChange.send() } }
    @AppStorage("core.noNotch.clickOpen") var noNotchClickOpen: Bool = false { willSet { objectWillChange.send() } }
    @AppStorage("core.noNotch.livePill") var noNotchLivePill: Bool = false { willSet { objectWillChange.send() } }
    /// Keep the Dock icon and app menu even when the Settings window is closed.
    @AppStorage("core.alwaysInDock") var alwaysShowInDock: Bool = false {
        willSet { objectWillChange.send() }
        didSet { AppPresence.update() }
    }
    @AppStorage("core.compactTabs") var compactTabs: Bool = false { willSet { objectWillChange.send() } }

    static let defaultAccentHex = "#0A84FF"
    static let defaultExpandedWidth: Double = 820

    private init() {
        // The old default accent (mint) was replaced by system blue; move users who never picked a color.
        let d = UserDefaults.standard
        if !d.bool(forKey: "core.accentMigrated.v2") {
            if d.string(forKey: "core.accentHex")?.uppercased() == "#5BE3B0" { d.removeObject(forKey: "core.accentHex") }
            d.set(true, forKey: "core.accentMigrated.v2")
        }
        // Auto panel width: users on an old default width (620/680) move to Auto; custom widths stay manual.
        if !d.bool(forKey: "core.widthMigrated.v3") {
            if d.object(forKey: "core.expandedWidthAuto") == nil, let w = d.object(forKey: "core.expandedWidth") as? Double {
                let oldDefault = abs(w - 620) < 0.5 || abs(w - 680) < 0.5
                d.set(oldDefault, forKey: "core.expandedWidthAuto")
                if oldDefault { d.removeObject(forKey: "core.expandedWidth") }
            }
            d.set(true, forKey: "core.widthMigrated.v3")
        }
    }

    /// Auto width for a display: round(visible width × 0.54) clamped to 700…1000.
    static func autoPanelWidth(for screen: NSScreen) -> CGFloat {
        min(max((screen.visibleFrame.width * 0.54).rounded(), 700), 1000)
    }

    func panelWidth(for screen: NSScreen) -> CGFloat {
        autoWidth ? Self.autoPanelWidth(for: screen) : CGFloat(expandedWidth)
    }

    var accentNSColor: NSColor { NSColor(hex: accentHex) ?? .systemBlue }

    // MARK: Launch at login

    /// Last error from registering the login item (shown in Settings).
    @Published private(set) var launchAtLoginError: String?

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            objectWillChange.send()
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                launchAtLoginError = nil
            } catch {
                launchAtLoginError = error.localizedDescription
            }
        }
    }

    /// The user must approve the login item in System Settings > General > Login Items.
    var launchAtLoginNeedsApproval: Bool { SMAppService.mainApp.status == .requiresApproval }

    func openLoginItemsSettings() { SMAppService.openSystemSettingsLoginItems() }

    /// Restores the look-and-behaviour defaults (does not touch installed features or their settings).
    func resetToDefaults() {
        objectWillChange.send()
        displayMode = .builtIn
        openTrigger = .hover
        hoverDelay = 0.15
        expandedWidth = Self.defaultExpandedWidth
        autoWidth = true
        accentHex = Self.defaultAccentHex
        haptics = true
        showLiveActivities = true
        hideInFullscreen = true
        simulatedNotchWidth = 190
        compactTabs = false
        hideEmptyTabs = true
        noNotchHoverOpen = false
        noNotchClickOpen = false
        noNotchLivePill = false
    }

    /// Re-read everything after an import.
    func reload() {
        objectWillChange.send()
        layoutChanged()
        FullscreenWatcher.shared.refresh()
    }

    private func layoutChanged() {
        NotificationCenter.default.post(name: .notchLayoutChanged, object: nil)
    }
}

extension Notification.Name {
    static let notchLayoutChanged = Notification.Name("bn.notchLayoutChanged")
    static let notchOpenTab = Notification.Name("bn.notchOpenTab") // object: module id String
    static let notchCollapse = Notification.Name("bn.notchCollapse")
    static let notchToggle = Notification.Name("bn.notchToggle")
    /// Post (object: nil, or the module id) when a module's `tabIsEmpty` changes.
    static let notchTabContentChanged = Notification.Name("bn.notchTabContentChanged")
}

extension NSColor {
    convenience init?(hex: String) {
        guard let c = HexColor.parse(hex) else { return nil }
        self.init(srgbRed: CGFloat(c.r), green: CGFloat(c.g), blue: CGFloat(c.b), alpha: 1)
    }
    var hexString: String {
        guard let c = usingColorSpace(.sRGB) else { return "#FFFFFF" }
        return HexColor.format(r: Double(c.redComponent), g: Double(c.greenComponent), b: Double(c.blueComponent))
    }
}

/// Dock icon / app menu: shown while Settings is open or when "Always show in Dock" is on.
@MainActor
enum AppPresence {
    static var settingsOpen = false { didSet { update() } }
    static func update() {
        let wanted: NSApplication.ActivationPolicy = (settingsOpen || AppSettings.shared.alwaysShowInDock) ? .regular : .accessory
        guard NSApp.activationPolicy() != wanted else { return }
        NSApp.setActivationPolicy(wanted)
        if wanted == .regular, let icon = NSImage(named: "AppIcon") { NSApp.applicationIconImage = icon }
    }
}

/// Helpers so modules can open the notch on their tab or collapse it.
@MainActor
enum Notch {
    static func open(tab id: String) { NotificationCenter.default.post(name: .notchOpenTab, object: id) }
    static func collapse() { NotificationCenter.default.post(name: .notchCollapse, object: nil) }
    /// Opens the notch on the last used tab, or collapses it when it is open.
    static func toggle() { NotificationCenter.default.post(name: .notchToggle, object: nil) }
}
