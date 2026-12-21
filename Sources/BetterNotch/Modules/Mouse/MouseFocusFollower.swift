import AppKit
import CoreGraphics

/// Focus follows pointer: when the pointer rests over another app's window for `delay` seconds,
/// that window is brought forward and its app becomes active.
/// macOS has no public "focus without raising", so the window is raised too.
@MainActor
final class MouseFocusFollower {
    var delay: Double = 0.3
    var excluded: [String] = []

    private var timer: Timer?
    private var lastPoint = CGPoint(x: -1, y: -1)
    private var stillSince: CFTimeInterval = 0
    private var handledPoint: CGPoint?
    private var focusTask: Task<Void, Never>?

    var isRunning: Bool { timer != nil }

    func start() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        timer?.invalidate(); timer = nil
        focusTask?.cancel(); focusTask = nil
        handledPoint = nil
    }

    private func tick() {
        let p = NSEvent.mouseLocation
        let now = CACurrentMediaTime()
        if p != lastPoint {
            lastPoint = p
            stillSince = now
            return
        }
        // Never interfere with drags, clicks or modifier-driven gestures.
        guard NSEvent.pressedMouseButtons == 0,
              NSEvent.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
              now - stillSince >= delay, handledPoint != p, focusTask == nil else { return }
        handledPoint = p
        focus(atCocoa: p)
    }

    private func focus(atCocoa p: CGPoint) {
        guard let primary = NSScreen.screens.first else { return }
        let point = CGPoint(x: p.x, y: primary.frame.maxY - p.y) // Quartz coordinates (top-left origin)
        guard let target = Self.windowUnder(point) else { return }
        let own = ProcessInfo.processInfo.processIdentifier
        guard target.pid != own, let app = NSRunningApplication(processIdentifier: target.pid),
              app.activationPolicy == .regular, !app.isHidden else { return }
        if let b = app.bundleIdentifier, excluded.contains(b) { return }
        if let front = NSWorkspace.shared.frontmostApplication, let b = front.bundleIdentifier, excluded.contains(b) { return }
        let isFrontApp = NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid
        // Same app and already the top window: nothing to do.
        if isFrontApp && target.isTopmostAppWindow { return }

        let activated = isFrontApp ? true : app.activate(options: [])
        let (pid, frame, number) = (target.pid, target.frame, target.number)
        focusTask = Task { [weak self] in
            let work = Task.detached(priority: .userInitiated) {
                SwitcherAccessibility.activate(pid: pid, title: "", frame: frame, id: .window(number), needsActivation: !activated)
            }
            await work.value
            self?.focusTask = nil
        }
    }

    private struct Target {
        let pid: pid_t
        let frame: CGRect
        let number: CGWindowID
        let isTopmostAppWindow: Bool
    }

    /// Front-to-back scan of on-screen windows. Returns nil when the pointer is over the menu bar,
    /// Dock, a panel or any non-standard layer, so hovering those never steals focus.
    private static func windowUnder(_ point: CGPoint) -> Target? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var seenNormal = false
        for info in list {
            guard let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds) else { continue }
            let alpha = info[kCGWindowAlpha as String] as? Double ?? 1
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            let containing = frame.contains(point) && alpha > 0.01
            if layer == 0 && !containing { seenNormal = true; continue }
            guard containing else { continue }
            guard layer == 0, frame.width >= 100, frame.height >= 70,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  let number = info[kCGWindowNumber as String] as? CGWindowID else { return nil }
            return Target(pid: pid, frame: frame, number: number, isTopmostAppWindow: !seenNormal)
        }
        return nil
    }
}
