import AppKit
import Combine
import SwiftUI

// Non-visual helpers used by the Settings window.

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

