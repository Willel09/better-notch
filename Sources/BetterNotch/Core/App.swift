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
    private var rebuildWork: DispatchWorkItem?
    private var toggleHotKey: HotKey?

    static let toggleShortcutKey = "core.toggleShortcut"

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = AppMenu.make()
        ModuleRegistry.shared.startEnabled()
        rebuildWindows()
        statusBar = StatusBarController()
        registerToggleHotKey()
        FullscreenWatcher.shared.onChange = { [weak self] in
            guard let self else { return }
            for c in self.controllers { c.setHidden(FullscreenWatcher.shared.isFullscreen(c.vm.screen)) }
        }

        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleRebuild() }
        }
        NotificationCenter.default.addObserver(forName: .notchLayoutChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleRebuild() }
        }
        NotificationCenter.default.addObserver(forName: .notchToggleShortcutChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.registerToggleHotKey() }
        }
        #if DEBUG
        installDebugHook()
        #endif
        AppPresence.update()
        if !UserDefaults.standard.bool(forKey: "core.onboarded") {
            OnboardingWindow.show()
        } else if !launchedAsLoginItem {
            // Opened by the user (Dock, Finder, Spotlight): it is an app, so show its window.
            SettingsWindow.show(module: nil)
        }
    }

    /// Captured in willFinishLaunching, while the launch Apple event is still current.
    private var launchedAsLoginItem = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        launchedAsLoginItem = Self.detectLoginItemLaunch()
    }

    /// Login-item launches carry keyAELaunchedAsLogInItem in the open-application event. When the event
    /// is missing, assume a login launch if launch-at-login is on (unsure → don't pop a window at login).
    private static func detectLoginItemLaunch() -> Bool {
        if let e = NSAppleEventManager.shared().currentAppleEvent {
            return e.eventID == AEEventID(kAEOpenApplication)
                && e.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
        }
        return AppSettings.shared.launchAtLogin
    }

    func applicationWillTerminate(_ notification: Notification) {
        toggleHotKey = nil
        ModuleRegistry.shared.stopAll()
        controllers.forEach { $0.close() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        SettingsWindow.show(module: nil)
        return true
    }

    /// Optional global shortcut that opens/closes the notch (Settings > General).
    private func registerToggleHotKey() {
        toggleHotKey = nil
        guard let s = Shortcut.load(Self.toggleShortcutKey, default: nil) else { return }
        toggleHotKey = HotKey(keyCode: s.keyCode, modifiers: s.flags) { Notch.toggle() }
    }

    #if DEBUG
    // Debug/automation hook (debug builds only — in release any local process could drive the app):
    //   swift Tools/notchctl.swift open:media
    // objects: "open:<moduleID>", "collapse", "enable:<id>", "disable:<id>", "settings:<id>", "onboarding"
    private func installDebugHook() {
        DistributedNotificationCenter.default().addObserver(forName: .init("app.betternotch.debug"), object: nil, queue: .main) { n in
            MainActor.assumeIsolated {
                guard let cmd = n.object as? String else { return }
                let parts = cmd.split(separator: ":", maxSplits: 1).map(String.init)
                guard let command = parts.first else { return }
                let arg = parts.count > 1 ? parts[1] : ""
                switch command {
                case "open": ModuleRegistry.shared.setEnabled(arg, true); Notch.open(tab: arg)
                case "collapse": Notch.collapse()
                case "toggle": Notch.toggle()
                case "enable": ModuleRegistry.shared.setEnabled(arg, true)
                case "disable": ModuleRegistry.shared.setEnabled(arg, false)
                case "onboarding": OnboardingWindow.show()
                case "settings": SettingsWindow.show(module: arg.isEmpty ? nil : arg)
                case "page": SettingsWindow.show(page: arg)
                default: break
                }
            }
        }
    }
    #endif

    /// Screen changes arrive in bursts (wake, lid, resolution, slider drags); rebuild once.
    private func scheduleRebuild() {
        rebuildWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.rebuildWindows() }
        rebuildWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: w)
    }

    private func rebuildWindows() {
        rebuildWork = nil
        controllers.forEach { $0.close() }
        let screens: [NSScreen]
        switch AppSettings.shared.displayMode {
        case .all: screens = NSScreen.screens
        case .main: screens = [NSScreen.screens.first].compactMap { $0 } // the menu-bar display
        case .builtIn: screens = [NotchApp.primaryScreen()].compactMap { $0 }
        }
        controllers = screens.map { NotchWindowController(screen: $0) }
        NotchWindowController.all = controllers
        FullscreenWatcher.shared.refresh()
        for c in controllers { c.setHidden(FullscreenWatcher.shared.isFullscreen(c.vm.screen)) }
        let primary = NotchApp.primaryScreen()
        NotchWindowController.primary = controllers.first { $0.vm.screen == primary } ?? controllers.first
    }
}

extension Notification.Name {
    static let notchToggleShortcutChanged = Notification.Name("bn.notchToggleShortcutChanged")
}

/// The app is a menu-bar accessory, but text fields still need an Edit menu for ⌘C/⌘V/⌘Z/⌘A,
/// and windows need ⌘W/⌘M. This menu is never visible; it only provides key equivalents.
@MainActor
enum AppMenu {
    static func make() -> NSMenu {
        let main = NSMenu()

        let appItem = NSMenuItem()
        let app = NSMenu(title: "Better Notch")
        app.addItem(withTitle: "About Better Notch", action: #selector(AppMenuTarget.about), keyEquivalent: "").target = AppMenuTarget.shared
        app.addItem(.separator())
        app.addItem(withTitle: "Settings…", action: #selector(AppMenuTarget.settings), keyEquivalent: ",").target = AppMenuTarget.shared
        app.addItem(.separator())
        app.addItem(withTitle: "Quit Better Notch", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = app
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        let pastePlain = edit.addItem(withTitle: "Paste and Match Style", action: #selector(NSTextView.pasteAsPlainText(_:)), keyEquivalent: "v")
        pastePlain.keyEquivalentModifierMask = [.command, .option, .shift]
        edit.addItem(withTitle: "Delete", action: #selector(NSText.delete(_:)), keyEquivalent: "")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Find…", action: #selector(NSResponder.performTextFinderAction(_:)), keyEquivalent: "f").tag = NSTextFinder.Action.showFindInterface.rawValue
        editItem.submenu = edit
        main.addItem(editItem)

        let windowItem = NSMenuItem()
        let window = NSMenu(title: "Window")
        window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowItem.submenu = window
        main.addItem(windowItem)
        NSApp.windowsMenu = window
        return main
    }
}

@MainActor
final class AppMenuTarget: NSObject {
    static let shared = AppMenuTarget()
    @objc func about() { SettingsWindow.show(page: "about") }
    @objc func settings() { SettingsWindow.show(module: nil) }
}
