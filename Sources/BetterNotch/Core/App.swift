import AppKit
import SwiftUI

@main
struct NotchApp {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    @MainActor static func primaryScreen() -> NSScreen? {
        NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main ?? NSScreen.screens.first
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var controllers: [NotchWindowController] = []
    private var statusBar: StatusBarController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        ModuleRegistry.shared.startEnabled()
        rebuildWindows()
        statusBar = StatusBarController()
        FullscreenWatcher.shared.onChange = { [weak self] in
            guard let self else { return }
            for c in self.controllers { c.setHidden(FullscreenWatcher.shared.isFullscreen(c.vm.screen)) }
        }

        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.rebuildWindows() }
        }
        NotificationCenter.default.addObserver(forName: .notchLayoutChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.rebuildWindows() }
        }
        // Debug/automation hook:
        //   swift -e 'import Foundation; DistributedNotificationCenter.default().postNotificationName(.init("app.betternotch.debug"), object: "open:media", deliverImmediately: true)'
        // objects: "open:<moduleID>", "collapse", "enable:<id>", "disable:<id>", "settings:<id>"
        DistributedNotificationCenter.default().addObserver(forName: .init("app.betternotch.debug"), object: nil, queue: .main) { n in
            MainActor.assumeIsolated {
                guard let cmd = n.object as? String else { return }
                let parts = cmd.split(separator: ":", maxSplits: 1).map(String.init)
                guard let command = parts.first else { return }
                let arg = parts.count > 1 ? parts[1] : ""
                switch command {
                case "open": ModuleRegistry.shared.setEnabled(arg, true); Notch.open(tab: arg)
                case "collapse": Notch.collapse()
                case "enable": ModuleRegistry.shared.setEnabled(arg, true)
                case "disable": ModuleRegistry.shared.setEnabled(arg, false)
                case "onboarding": OnboardingWindow.show()
                case "settings": SettingsWindow.show(module: arg.isEmpty ? nil : arg)
                default: break
                }
            }
        }
        if !UserDefaults.standard.bool(forKey: "core.onboarded") {
            UserDefaults.standard.set(true, forKey: "core.onboarded")
            OnboardingWindow.show()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        SettingsWindow.show(module: nil)
        return true
    }

    private func rebuildWindows() {
        controllers.forEach { $0.close() }
        let screens: [NSScreen]
        switch AppSettings.shared.displayMode {
        case .all: screens = NSScreen.screens
        case .main: screens = [NSScreen.main ?? NSScreen.screens.first].compactMap { $0 }
        case .builtIn: screens = [NotchApp.primaryScreen()].compactMap { $0 }
        }
        controllers = screens.map { NotchWindowController(screen: $0) }
        for c in controllers { c.setHidden(FullscreenWatcher.shared.isFullscreen(c.vm.screen)) }
        let primary = NotchApp.primaryScreen()
        NotchWindowController.primary = controllers.first { $0.vm.screen == primary } ?? controllers.first
    }
}
