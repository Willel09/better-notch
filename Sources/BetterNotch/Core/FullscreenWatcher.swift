import AppKit
import CoreGraphics

/// Tells whether some app is fullscreen on a given screen (so the notch can step aside).
@MainActor
final class FullscreenWatcher {
    static let shared = FullscreenWatcher()
    private(set) var fullscreenScreens: Set<CGDirectDisplayID> = []
    var onChange: (() -> Void)?
    private var timer: Timer?

    private init() {
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didActivateApplicationNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleCheck() }
            }
        }
        // Cheap safety net for apps entering fullscreen without switching apps.
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
    }

    func isFullscreen(_ screen: NSScreen) -> Bool {
        guard let id = screen.displayID else { return false }
        return fullscreenScreens.contains(id)
    }

    private func scheduleCheck() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.check() }
    }

    private func check() {
        guard AppSettings.shared.hideInFullscreen else {
            if !fullscreenScreens.isEmpty { fullscreenScreens = []; onChange?() }
            return
        }
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let myPID = ProcessInfo.processInfo.processIdentifier
        var menuBarScreens = Set<CGDirectDisplayID>()
        var coveringScreens = Set<CGDirectDisplayID>()
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        for w in info {
            guard let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  let layer = w[kCGWindowLayer as String] as? Int,
                  let pid = w[kCGWindowOwnerPID as String] as? Int32, pid != myPID else { continue }
            let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            for s in NSScreen.screens {
                guard let id = s.displayID else { continue }
                // CG window coords: top-left origin on the primary display.
                let sf = CGRect(x: s.frame.minX, y: primaryHeight - s.frame.maxY, width: s.frame.width, height: s.frame.height)
                let owner = w[kCGWindowOwnerName as String] as? String ?? ""
                if owner == "Window Server", (w[kCGWindowName as String] as? String) == "Menubar", sf.intersects(r) { menuBarScreens.insert(id) }
                if layer == 0, abs(r.width - sf.width) < 1, abs(r.height - sf.height) < 1, abs(r.minX - sf.minX) < 1, abs(r.minY - sf.minY) < 1 {
                    coveringScreens.insert(id)
                }
            }
        }
        let fs = coveringScreens.subtracting(menuBarScreens)
        if fs != fullscreenScreens { fullscreenScreens = fs; onChange?() }
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID? { deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID }
}
