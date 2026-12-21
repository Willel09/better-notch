import AppKit
import SwiftUI

// Shared Mac helpers used by the Dashboard cards (launcher, shortcuts, focus).
// No module of its own: everything here is reached through DashboardModule.

/// An application found on disk.
struct MXApp: Identifiable, Hashable, Sendable {
    let path: String
    let name: String
    var id: String { path }
}

/// Finds installed apps in the standard folders plus any extra folders the user adds.
@MainActor
final class MXAppCatalog: ObservableObject {
    static let shared = MXAppCatalog()
    static let extraFoldersKey = prefKey("dashboard", "extraAppFolders")

    @Published private(set) var apps: [MXApp] = []
    @Published private(set) var scanning = false
    private var lastScan: Date?
    private var rescanPending = false

    var extraFolders: [String] {
        get { UserDefaults.standard.stringArray(forKey: Self.extraFoldersKey) ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: Self.extraFoldersKey); rescan(force: true) }
    }

    func rescan(force: Bool = false) {
        if scanning { if force { rescanPending = true }; return }
        if !force, let lastScan, Date().timeIntervalSince(lastScan) < 120, !apps.isEmpty { return }
        scanning = true
        let roots = ["/Applications", "/System/Applications", "/System/Applications/Utilities",
                     "/Applications/Utilities", NSHomeDirectory() + "/Applications"] + extraFolders
        Task.detached(priority: .utility) {
            let found = MXAppCatalog.scan(roots)
            await MainActor.run {
                self.apps = found
                self.scanning = false
                self.lastScan = Date()
                if self.rescanPending { self.rescanPending = false; self.rescan(force: true) }
            }
        }
    }

    nonisolated private static func scan(_ roots: [String]) -> [MXApp] {
        let fm = FileManager.default
        var seen = Set<String>()
        var out: [MXApp] = []
        for root in roots {
            guard let items = try? fm.contentsOfDirectory(atPath: root) else { continue }
            for item in items {
                let full = (root as NSString).appendingPathComponent(item)
                if item.hasSuffix(".app") {
                    guard !seen.contains(full) else { continue }
                    seen.insert(full)
                    out.append(MXApp(path: full, name: (item as NSString).deletingPathExtension))
                } else if !item.hasPrefix(".") {
                    // One level deep: folders such as /Applications/Adobe Photoshop/…app
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: full, isDirectory: &isDir), isDir.boolValue,
                          let sub = try? fm.contentsOfDirectory(atPath: full) else { continue }
                    for s in sub where s.hasSuffix(".app") {
                        let p = (full as NSString).appendingPathComponent(s)
                        guard !seen.contains(p) else { continue }
                        seen.insert(p)
                        out.append(MXApp(path: p, name: (s as NSString).deletingPathExtension))
                    }
                }
            }
        }
        return out.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}

/// Small cache so icons are not re-read from disk on every redraw.
@MainActor
enum MXIconCache {
    private static var cache: [String: NSImage] = [:]

    static func icon(for path: String, custom: String? = nil) -> NSImage {
        let key = (custom ?? "") + "|" + path
        if let i = cache[key] { return i }
        var img: NSImage?
        if let custom, !custom.isEmpty { img = NSImage(contentsOfFile: custom) }
        if img == nil { img = NSWorkspace.shared.icon(forFile: path) }
        let result = img ?? NSImage(systemSymbolName: "questionmark.app", accessibilityDescription: nil) ?? NSImage()
        if cache.count > 400 { cache.removeAll() }
        cache[key] = result
        return result
    }

    static func invalidate() { cache.removeAll() }
}

/// macOS Shortcuts (the Shortcuts app) through the public `shortcuts` command-line tool.
@MainActor
final class MXShortcuts: ObservableObject {
    static let shared = MXShortcuts()
    static let tool = "/usr/bin/shortcuts"

    @Published private(set) var names: [String] = []
    @Published private(set) var loading = false
    @Published private(set) var running: String?
    @Published private(set) var lastError: String?

    var available: Bool { FileManager.default.isExecutableFile(atPath: Self.tool) }

    func reload() {
        guard available, !loading else { return }
        loading = true
        Shell.async(Self.tool, ["list"]) { [weak self] out, status in
            guard let self else { return }
            self.loading = false
            if status == 0 {
                self.names = out.split(separator: "\n").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                self.lastError = nil
            } else {
                self.lastError = "Couldn't list shortcuts."
            }
        }
    }

    func run(_ name: String) {
        guard available, running == nil else { return }
        running = name
        // A shortcut that waits for input must not lock out every other one forever.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000_000)
            if self?.running == name { self?.running = nil }
        }
        Shell.async(Self.tool, ["run", name]) { [weak self] _, status in
            guard let self else { return }
            if self.running == name { self.running = nil }
            self.lastError = status == 0 ? nil : "\u{201C}\(name)\u{201D} failed."
            LiveActivityCenter.shared.flash(LiveActivity(
                id: "dashboard.shortcut",
                priority: 100,
                leading: AnyView(Image(systemName: status == 0 ? "checkmark.circle.fill" : "xmark.octagon.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(status == 0 ? Theme.accent : .red)),
                trailing: AnyView(Text(name).font(.system(size: 11, weight: .medium)).lineLimit(1).foregroundStyle(.white))))
        }
    }

    func openEditor(_ name: String) {
        var c = URLComponents(string: "shortcuts://open-shortcut")!
        c.queryItems = [URLQueryItem(name: "name", value: name)]
        if let u = c.url { NSWorkspace.shared.open(u) }
    }

    /// Stable tint per shortcut name.
    static func tint(for name: String) -> Color {
        let palette: [Color] = [.orange, .pink, .purple, .blue, .teal, .green, .yellow, .red, .indigo, .mint]
        let h = name.unicodeScalars.reduce(UInt32(5381)) { ($0 &* 33) &+ $1.value }
        return palette[Int(h % UInt32(palette.count))]
    }
}

/// Best-effort read of the active Focus mode.
/// macOS has no public API that names the current Focus; its state lives in
/// ~/Library/DoNotDisturb/DB, which is readable only with Full Disk Access.
enum MXFocus {
    struct Mode: Hashable, Sendable { let id: String; let name: String }

    private static var base: String { NSHomeDirectory() + "/Library/DoNotDisturb/DB" }

    static var readable: Bool { FileManager.default.isReadableFile(atPath: base + "/ModeConfigurations.json") }

    /// All configured Focus modes (needs Full Disk Access).
    static func modes() -> [Mode] {
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: base + "/ModeConfigurations.json")),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let data = (o["data"] as? [[String: Any]])?.first,
              let configs = data["modeConfigurations"] as? [String: Any] else { return [] }
        return configs.compactMap { key, v in
            guard let mode = (v as? [String: Any])?["mode"] as? [String: Any], let name = mode["name"] as? String else { return nil }
            return Mode(id: mode["modeIdentifier"] as? String ?? key, name: name)
        }.sorted { $0.name < $1.name }
    }

    /// Name of the active Focus, nil when none (or when the files can't be read).
    static func activeName() -> String? {
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: base + "/Assertions.json")),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let data = (o["data"] as? [[String: Any]])?.first,
              let records = data["storeAssertionRecords"] as? [[String: Any]],
              let last = records.last,
              let details = last["assertionDetails"] as? [String: Any],
              let modeID = details["assertionDetailsModeIdentifier"] as? String else { return nil }
        return modes().first { $0.id == modeID }?.name ?? modeID.components(separatedBy: ".").last
    }
}
