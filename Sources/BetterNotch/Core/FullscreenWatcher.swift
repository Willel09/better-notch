import AppKit
import CoreGraphics

/// Tells whether some app is fullscreen on a given screen (so the notch can step aside).
/// The window-list scan runs off the main thread; results are published on main.
@MainActor
final class FullscreenWatcher {
    static let shared = FullscreenWatcher()
    private(set) var fullscreenScreens: Set<CGDirectDisplayID> = []
    var onChange: (() -> Void)?
    private var timer: Timer?
    private var checking = false
    private var pendingCheck: DispatchWorkItem?

    private init() {
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didActivateApplicationNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleCheck() }
            }
        }
        // Cheap safety net for apps entering fullscreen without switching apps.
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        t.tolerance = 0.5
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func isFullscreen(_ screen: NSScreen) -> Bool {
        guard let id = screen.displayID else { return false }
        return fullscreenScreens.contains(id)
    }

    /// Re-evaluate now (setting toggled, displays changed).
    func refresh() { check() }

    private func scheduleCheck() {
        pendingCheck?.cancel()
        // Space-switch animations take a moment before the window list settles.
        let w = DispatchWorkItem { [weak self] in self?.check() }
        pendingCheck = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: w)
    }

    private struct ScreenInfo: Sendable { let id: CGDirectDisplayID; let cgFrame: CGRect; let topInset: CGFloat }

    private func check() {
        guard AppSettings.shared.hideInFullscreen else {
            if !fullscreenScreens.isEmpty { fullscreenScreens = []; onChange?() }
            return
        }
        guard !checking else { return }
        checking = true
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let screens: [ScreenInfo] = NSScreen.screens.compactMap { s in
            guard let id = s.displayID else { return nil }
            // CG window coords: top-left origin on the primary display.
            return ScreenInfo(id: id, cgFrame: CGRect(x: s.frame.minX, y: primaryHeight - s.frame.maxY, width: s.frame.width, height: s.frame.height),
                              topInset: s.safeAreaInsets.top)
        }
        let myPID = ProcessInfo.processInfo.processIdentifier
        DispatchQueue.global(qos: .utility).async {
            let fs = Self.scan(screens: screens, myPID: myPID)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let watcher = FullscreenWatcher.shared
                    watcher.checking = false
                    guard AppSettings.shared.hideInFullscreen else { return }
                    if fs != watcher.fullscreenScreens { watcher.fullscreenScreens = fs; watcher.onChange?() }
                }
            }
        }
    }

    nonisolated private static func scan(screens: [ScreenInfo], myPID: Int32) -> Set<CGDirectDisplayID> {
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var menuBarScreens = Set<CGDirectDisplayID>()
        var coveringScreens = Set<CGDirectDisplayID>()
        for w in info {
            guard let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  let layer = w[kCGWindowLayer as String] as? Int,
                  let pid = w[kCGWindowOwnerPID as String] as? Int32, pid != myPID else { continue }
            let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            let owner = w[kCGWindowOwnerName as String] as? String ?? ""
            let isMenuBar = owner == "Window Server" && (w[kCGWindowName as String] as? String) == "Menubar"
            for s in screens {
                if isMenuBar, s.cgFrame.intersects(r) { menuBarScreens.insert(s.id) }
                if layer == 0, FullscreenGeometry.covers(window: r, screen: s.cgFrame, topInset: s.topInset) {
                    coveringScreens.insert(s.id)
                }
            }
        }
        return coveringScreens.subtracting(menuBarScreens)
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID? { deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID }
}
