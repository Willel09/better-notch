import AppKit
import SwiftUI

/// Pops a module out of the notch into its own window (stays open when the notch closes).
@MainActor
enum ModuleWindow {
    private static var windows: [String: NSWindow] = [:]
    private static var closeObservers: [String: NSObjectProtocol] = [:]

    static func isOpen(_ id: String) -> Bool { windows[id]?.isVisible ?? false }

    static func toggle(_ module: NotchModule) {
        if let w = windows[module.id], w.isVisible { w.close(); return }
        open(module)
    }

    static func open(_ module: NotchModule) {
        if let w = windows[module.id] { w.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return }
        let size = NSSize(width: 660, height: max(220, module.preferredHeight + 40))
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.title = module.title
        w.titlebarAppearsTransparent = true
        w.appearance = NSAppearance(named: .darkAqua)
        w.backgroundColor = .black
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 420, height: 200)
        w.contentView = NSHostingView(rootView:
            module.notchView()
                .padding(.horizontal, 16).padding(.bottom, 16).padding(.top, 34)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
                .notchStyle())
        w.setFrameAutosaveName("BetterNotchModule.\(module.id)")
        if !w.setFrameUsingName("BetterNotchModule.\(module.id)") { w.center() }
        windows[module.id] = w
        let id = module.id
        closeObservers[id] = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { _ in
            MainActor.assumeIsolated {
                windows[id] = nil
                if let o = closeObservers.removeValue(forKey: id) { NotificationCenter.default.removeObserver(o) }
            }
        }
        Notch.collapse()
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    /// Close windows of modules that were uninstalled.
    static func closeDisabled() {
        for (id, w) in windows where !ModuleRegistry.shared.isEnabled(id) { w.close() }
    }
}
