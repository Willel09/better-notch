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

    @AppStorage("core.displayMode") var displayMode: NotchDisplayMode = .builtIn { didSet { changed() } }
    @AppStorage("core.openTrigger") var openTrigger: OpenTrigger = .hover
    @AppStorage("core.hoverDelay") var hoverDelay: Double = 0.15
    @AppStorage("core.expandedWidth") var expandedWidth: Double = 660
    @AppStorage("core.accentHex") var accentHex: String = "#5BE3B0" { didSet { objectWillChange.send() } }
    @AppStorage("core.haptics") var haptics: Bool = true
    @AppStorage("core.showLiveActivities") var showLiveActivities: Bool = true
    @AppStorage("core.hideInFullscreen") var hideInFullscreen: Bool = true
    @AppStorage("core.lastTab") var lastTab: String = "dashboard"
    @AppStorage("core.simulatedNotchWidth") var simulatedNotchWidth: Double = 190
    @AppStorage("core.compactTabs") var compactTabs: Bool = false

    var accentNSColor: NSColor { NSColor(hex: accentHex) ?? .systemTeal }

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do { newValue ? try SMAppService.mainApp.register() : try SMAppService.mainApp.unregister() } catch {}
            objectWillChange.send()
        }
    }

    private func changed() {
        objectWillChange.send()
        NotificationCenter.default.post(name: .notchLayoutChanged, object: nil)
    }
}

extension Notification.Name {
    static let notchLayoutChanged = Notification.Name("bn.notchLayoutChanged")
    static let notchOpenTab = Notification.Name("bn.notchOpenTab") // object: module id String
    static let notchCollapse = Notification.Name("bn.notchCollapse")
}

extension NSColor {
    convenience init?(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        self.init(srgbRed: CGFloat((v >> 16) & 0xff) / 255, green: CGFloat((v >> 8) & 0xff) / 255, blue: CGFloat(v & 0xff) / 255, alpha: 1)
    }
    var hexString: String {
        guard let c = usingColorSpace(.sRGB) else { return "#FFFFFF" }
        return String(format: "#%02X%02X%02X", Int(c.redComponent * 255), Int(c.greenComponent * 255), Int(c.blueComponent * 255))
    }
}

/// Helpers so modules can open the notch on their tab or collapse it.
@MainActor
enum Notch {
    static func open(tab id: String) { NotificationCenter.default.post(name: .notchOpenTab, object: id) }
    static func collapse() { NotificationCenter.default.post(name: .notchCollapse, object: nil) }
}
