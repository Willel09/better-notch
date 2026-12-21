import AppKit
import ApplicationServices

/// Opt-in: quits an app once its last window is closed (Windows-style behavior).
/// Only the frontmost app is watched. The app must have had at least one window that we saw,
/// then report zero windows twice in a row through Accessibility *and* have no usable window
/// left anywhere in the window server's list (other Spaces, minimized), before it is asked to quit
/// with a normal terminate() — so unsaved-changes prompts still appear.
@MainActor
final class QuitGuardLastWindowWatcher {
    var isEligible: (NSRunningApplication) -> Bool = { _ in false }
    var onQuit: (String) -> Void = { _ in }

    private var timer: Timer?
    private var counts: [pid_t: Int] = [:]
    private var zeroStreak: [pid_t: Int] = [:]
    private var busy = false
    private var terminateObserver: NSObjectProtocol?

    var isRunning: Bool { timer != nil }

    func start() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        terminateObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated {
                guard let self, let pid else { return }
                self.counts[pid] = nil
                self.zeroStreak[pid] = nil
            }
        }
    }

    func stop() {
        timer?.invalidate(); timer = nil
        if let o = terminateObserver { NSWorkspace.shared.notificationCenter.removeObserver(o); terminateObserver = nil }
        counts.removeAll(); zeroStreak.removeAll()
        busy = false
    }

    private func tick() {
        guard !busy, AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication,
              app.activationPolicy == .regular, !app.isTerminated, !app.isHidden,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        guard isEligible(app) else { counts[app.processIdentifier] = nil; return }
        busy = true
        let pid = app.processIdentifier
        Task { [weak self] in
            let count = await Task.detached(priority: .utility) { QuitGuardWindowCounter.count(pid: pid) }.value
            guard let self, self.timer != nil else { return }
            self.busy = false
            self.update(pid: pid, count: count)
        }
    }

    private func update(pid: pid_t, count: Int?) {
        guard let count else { return } // AX did not answer: never guess.
        let previous = counts[pid] ?? 0
        if count > 0 {
            counts[pid] = count
            zeroStreak[pid] = nil
            return
        }
        guard previous > 0 else { return }
        let streak = (zeroStreak[pid] ?? 0) + 1
        zeroStreak[pid] = streak
        guard streak >= 2 else { return }
        counts[pid] = nil
        zeroStreak[pid] = nil
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated, !app.isHidden,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid, isEligible(app),
              !QuitGuardWindowCounter.hasAnyServerWindow(pid: pid) else { return }
        let name = app.localizedName ?? "App"
        if app.terminate() { onQuit(name) }
    }
}

enum QuitGuardWindowCounter {
    /// Standard windows and dialogs reported by Accessibility; nil if the app did not answer.
    static func count(pid: pid_t) -> Int? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value)
        if err == .noValue { return 0 }
        guard err == .success, let windows = value as? [AXUIElement] else { return nil }
        var n = 0
        for w in windows {
            var sub: CFTypeRef?
            AXUIElementSetMessagingTimeout(w, 0.25)
            guard AXUIElementCopyAttributeValue(w, kAXSubroleAttribute as CFString, &sub) == .success else {
                n += 1 // Unknown subrole: count it, staying on the safe side.
                continue
            }
            let s = sub as? String ?? ""
            if s == kAXStandardWindowSubrole as String || s == kAXDialogSubrole as String { n += 1 }
        }
        return n
    }

    /// True when the window server still lists a normal-sized window of the app on any Space
    /// (including minimized ones). Used as a final safety check before quitting.
    static func hasAnyServerWindow(pid: pid_t) -> Bool {
        let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.contains { info in
            guard info[kCGWindowOwnerPID as String] as? pid_t == pid,
                  info[kCGWindowLayer as String] as? Int == 0,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds) else { return false }
            // Off-screen entries cover other Spaces and minimized windows (and sometimes windows an app
            // keeps cached after closing — then we err on the side of not quitting).
            return frame.width >= 100 && frame.height >= 70
        }
    }
}
