import SwiftUI
import AppKit
import CoreGraphics

private let qgMarker: Int64 = 0x42_4E_51_47 // "BNQG"

private func qgTapCallback(_ proxy: CGEventTapProxy, _ type: CGEventType, _ event: CGEvent, _ refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let module = Unmanaged<QuitGuardModule>.fromOpaque(refcon).takeUnretainedValue()
    let swallow: Bool = MainActor.assumeIsolated { module.handle(type: type, event: event) }
    return swallow ? nil : Unmanaged.passUnretained(event)
}

@MainActor
private final class QGProgress: ObservableObject {
    @Published var value: Double = 0
    @Published var label: String = ""
}

private struct QGOverlayView: View {
    @ObservedObject var progress: QGProgress
    var showBar: Bool
    var body: some View {
        VStack(spacing: 6) {
            Text(progress.label).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
            if showBar { NotchBar(value: progress.value, height: 6).frame(width: 220) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

@MainActor
final class QuitGuardModule: NotchModule, ObservableObject {
    let id = "quitguard"
    let title = "Quit Guard"
    let symbol = "hand.raised.fill"
    let category = ModuleCategory.windows
    let summary = "Stop accidental ⌘Q and ⌘W: hold, double-press or an extra modifier to confirm, per app. Optionally quit apps when their last window closes."
    let hasNotchTab = false
    var permissions: [PermissionKind] { [.accessibility] }

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var retryTimer: Timer?

    // Hold / double-press state
    private let progress = QGProgress()
    private var holdTimer: Timer?
    private var holdStart: Date?
    private var holdKey: Int64 = -1
    private var completedKey: Int64 = -1
    private var lastPress: [Int64: (date: Date, pid: pid_t)] = [:]
    private var holdPID: pid_t = -1
    private var activationObserver: NSObjectProtocol?
    private var hideWork: DispatchWorkItem?
    private let lastWindow = QuitGuardLastWindowWatcher()
    private var defaultsObserver: NSObjectProtocol?

    // MARK: prefs (read live from UserDefaults)
    private var d: UserDefaults { .standard }
    private func pref(_ k: String) -> String { prefKey(id, k) }
    private var mode: String { d.string(forKey: pref("mode")) ?? "hold" }
    private var holdDuration: Double { d.object(forKey: pref("duration")) as? Double ?? 0.8 }
    private var guardClose: Bool { d.bool(forKey: pref("guardClose")) }
    private var scope: String { d.string(forKey: pref("scope")) ?? "allExcept" }
    private var exceptIDs: [String] { InputAppList.parse(d.string(forKey: pref("except")) ?? "com.apple.finder") }
    private var onlyIDs: [String] { InputAppList.parse(d.string(forKey: pref("only")) ?? "") }
    private var extraModifier: CGEventFlags { d.string(forKey: pref("extraModifier")) == "shift" ? .maskShift : .maskAlternate }
    private var extraSymbol: String { d.string(forKey: pref("extraModifier")) == "shift" ? "⇧" : "⌥" }
    private var quitOnLastWindow: Bool { d.bool(forKey: pref("quitLastWindow")) }
    private var lastScope: String { d.string(forKey: pref("lastScope")) ?? "onlyThese" }
    private var lastOnlyIDs: [String] { InputAppList.parse(d.string(forKey: pref("lastOnly")) ?? "") }
    private var lastExceptIDs: [String] { InputAppList.parse(d.string(forKey: pref("lastExcept")) ?? "com.apple.finder") }

    // MARK: lifecycle

    func start() {
        if activationObserver == nil {
            activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.cancelHold()
                    self.lastPress.removeAll()
                    self.hideOverlay()
                }
            }
        }
        lastWindow.isEligible = { [weak self] app in
            guard let self, let b = app.bundleIdentifier, b != "com.apple.finder" else { return false }
            return self.lastScope == "onlyThese" ? self.lastOnlyIDs.contains(b) : !self.lastExceptIDs.contains(b)
        }
        lastWindow.onQuit = { [weak self] name in
            guard let self else { return }
            self.progress.label = "Quit \(name) — last window closed"
            self.showOverlay(bar: false)
            self.scheduleHide(after: 1.4)
        }
        if defaultsObserver == nil {
            defaultsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.syncLastWindow() }
            }
        }
        syncLastWindow()
        installTap()
        retryTimer?.invalidate(); retryTimer = nil
        if tap == nil {
            retryTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    if self.tap == nil { self.installTap() }
                    if self.tap != nil { self.retryTimer?.invalidate(); self.retryTimer = nil }
                }
            }
        }
    }

    func stop() {
        retryTimer?.invalidate(); retryTimer = nil
        if let o = activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(o); activationObserver = nil }
        if let o = defaultsObserver { NotificationCenter.default.removeObserver(o); defaultsObserver = nil }
        lastWindow.stop()
        removeTap()
        cancelHold()
        completedKey = -1
        lastPress.removeAll()
        hideWork?.cancel()
        hideWork = nil
        NotchOverlay.shared.dismiss(id: "quitguard")
    }

    private func syncLastWindow() {
        if quitOnLastWindow { lastWindow.start() } else { lastWindow.stop() }
    }

    private func installTap() {
        guard tap == nil, AXIsProcessTrusted() else { return }
        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue) | (1 << CGEventType.flagsChanged.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: mask, callback: qgTapCallback, userInfo: refcon) else { return }
        tap = t
        let s = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0)
        source = s
        CFRunLoopAddSource(CFRunLoopGetMain(), s, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
    }

    private func removeTap() {
        if let t = tap { CGEvent.tapEnable(tap: t, enable: false); CFMachPortInvalidate(t) }
        if let s = source { CFRunLoopRemoveSource(CFRunLoopGetMain(), s, .commonModes) }
        tap = nil; source = nil
    }

    // MARK: event handling — returns true to swallow

    fileprivate func handle(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            return false
        }
        if event.getIntegerValueField(.eventSourceUserData) == qgMarker { return false }

        switch type {
        case .flagsChanged:
            if holdKey >= 0 && !event.flags.contains(.maskCommand) { cancelHold() }
            return false
        case .keyUp:
            let key = event.getIntegerValueField(.keyboardEventKeycode)
            if key == holdKey { cancelHold(); return true }
            if key == completedKey { completedKey = -1; return true }
            return false
        case .keyDown:
            return handleKeyDown(event)
        default:
            return false
        }
    }

    private func handleKeyDown(_ event: CGEvent) -> Bool {
        let key = event.getIntegerValueField(.keyboardEventKeycode)
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        // Swallow auto-repeat of a key we are already tracking.
        if isRepeat && (key == holdKey || key == completedKey) { return true }
        // A fresh press means any earlier release was missed (e.g. tap was disabled): forget it.
        if !isRepeat && key == completedKey { completedKey = -1 }

        let f = event.flags
        guard f.contains(.maskCommand), !f.contains(.maskControl) else { return false }
        let extra = f.intersection([.maskAlternate, .maskShift])
        guard key == 12 || (key == 13 && guardClose) else { return false }

        if mode == "modifier" {
            // Plain ⌘Q is blocked; ⌘ + the chosen extra modifier + Q quits.
            guard extra.isEmpty || extra == extraModifier else { return false }
            guard isProtected(InputAppList.frontmostID()) else { return false }
            if isRepeat { return true }
            guard let frontApp = NSWorkspace.shared.frontmostApplication else { return false }
            let pid = frontApp.processIdentifier
            completedKey = key
            if extra == extraModifier {
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        self?.hideOverlay()
                        self?.perform(key: CGKeyCode(key), flags: .maskCommand, pid: pid)
                    }
                }
            } else {
                let app = frontApp.localizedName ?? "this app"
                let combo = "⌘\(extraSymbol)\(key == 12 ? "Q" : "W")"
                let label = key == 12 ? "Press \(combo) to quit \(app)" : "Press \(combo) to close in \(app)"
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.progress.label = label
                        self.showOverlay(bar: false)
                        self.scheduleHide(after: 1.4)
                    }
                }
            }
            return true
        }

        guard extra.isEmpty else { return false }
        guard isProtected(InputAppList.frontmostID()) else { return false }
        if isRepeat { return mode == "hold" }

        guard let frontApp = NSWorkspace.shared.frontmostApplication else { return false }
        let pid = frontApp.processIdentifier
        let app = frontApp.localizedName ?? "this app"
        let keyName = key == 12 ? "⌘Q" : "⌘W"

        if mode == "double" {
            let now = Date()
            if let last = lastPress[key], last.pid == pid, now.timeIntervalSince(last.date) <= 1.0 {
                lastPress[key] = nil
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        self?.hideOverlay()
                        self?.perform(key: CGKeyCode(key), flags: f, pid: pid)
                    }
                }
                return true
            }
            lastPress[key] = (now, pid)
            let label = key == 12 ? "Press \(keyName) again to quit \(app)" : "Press \(keyName) again to close in \(app)"
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.lastPress[key]?.pid == pid else { return }
                    self.progress.label = label
                    self.showOverlay(bar: false)
                    self.scheduleHide(after: 1.0)
                }
            }
            return true
        }

        // hold mode
        cancelHold()
        holdKey = key
        holdPID = pid
        holdStart = Date()
        progress.value = 0
        let label = key == 12 ? "Hold \(keyName) to quit \(app)" : "Hold \(keyName) to close window in \(app)"
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.holdKey == key, self.holdPID == pid else { return }
                self.progress.label = label
                self.showOverlay(bar: true)
            }
        }
        let flags = f
        let dur = max(0.2, holdDuration)
        holdTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] t in
            Task { @MainActor in
                guard let self, let start = self.holdStart else { return }
                if NSWorkspace.shared.frontmostApplication?.processIdentifier != self.holdPID {
                    self.cancelHold()
                    return
                }
                let p = Date().timeIntervalSince(start) / dur
                self.progress.value = min(p, 1)
                if p >= 1 {
                    let k = self.holdKey
                    let pid = self.holdPID
                    self.cancelHold(keepCompleted: true)
                    self.completedKey = k
                    self.hideOverlay()
                    self.perform(key: CGKeyCode(k), flags: flags, pid: pid)
                }
            }
        }
        return true
    }

    private func perform(key: CGKeyCode, flags: CGEventFlags, pid: pid_t) {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down) else { continue }
            e.flags = flags
            e.setIntegerValueField(.eventSourceUserData, value: qgMarker)
            e.post(tap: .cgSessionEventTap)
        }
    }

    private func cancelHold(keepCompleted: Bool = false) {
        holdTimer?.invalidate(); holdTimer = nil
        holdStart = nil
        holdPID = -1
        if holdKey >= 0 {
            holdKey = -1
            if !keepCompleted { hideOverlay() }
        }
    }

    private func showOverlay(bar: Bool) {
        hideWork?.cancel()
        NotchOverlay.shared.present(id: "quitguard", size: CGSize(width: 300, height: bar ? 44 : 30), AnyView(QGOverlayView(progress: progress, showBar: bar)))
    }

    private func hideOverlay() { hideWork?.cancel(); NotchOverlay.shared.dismiss(id: "quitguard") }

    private func scheduleHide(after s: Double) {
        hideWork?.cancel()
        let w = DispatchWorkItem { NotchOverlay.shared.dismiss(id: "quitguard") }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + s, execute: w)
    }

    private func isProtected(_ bundleID: String?) -> Bool {
        guard let b = bundleID else { return false }
        if scope == "onlyThese" { return onlyIDs.contains(b) }
        return !exceptIDs.contains(b)
    }

    // MARK: settings

    func settingsView() -> AnyView? { AnyView(QuitGuardSettings(id: id)) }
}

private struct QuitGuardSettings: View {
    let id: String
    @StateObject private var trust = InputTrustWatcher()
    @AppStorage(prefKey("quitguard", "mode")) private var mode = "hold"
    @AppStorage(prefKey("quitguard", "duration")) private var duration = 0.8
    @AppStorage(prefKey("quitguard", "guardClose")) private var guardClose = false
    @AppStorage(prefKey("quitguard", "scope")) private var scope = "allExcept"
    @AppStorage(prefKey("quitguard", "extraModifier")) private var extraModifier = "option"
    @AppStorage(prefKey("quitguard", "quitLastWindow")) private var quitLastWindow = false
    @AppStorage(prefKey("quitguard", "lastScope")) private var lastScope = "onlyThese"

    private var helpText: String {
        switch mode {
        case "double": return "The first press only shows a hint; press the same shortcut again within 1 s in the same app to confirm."
        case "modifier": return "The plain shortcut is blocked in protected apps; add the chosen modifier to confirm."
        default: return "Keep the shortcut pressed until the bar fills; releasing early cancels."
        }
    }

    var body: some View {
        if !trust.trusted {
            PermissionNeededView(kind: .accessibility).frame(minHeight: 200)
        } else {
            Form {
                Section("Confirmation") {
                    Picker("Method", selection: $mode) {
                        Text("Hold the shortcut").tag("hold")
                        Text("Press twice within 1 s").tag("double")
                        Text("Require an extra modifier").tag("modifier")
                    }
                    if mode == "modifier" {
                        Picker("Extra modifier", selection: $extraModifier) {
                            Text("⌥ Option (⌘⌥Q)").tag("option")
                            Text("⇧ Shift (⌘⇧Q)").tag("shift")
                        }
                        Text("Plain ⌘Q is blocked in protected apps and a hint shows the combination that quits.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if mode == "hold" {
                        HStack {
                            Slider(value: $duration, in: 0.3...2.0, step: 0.1) { Text("Hold time") }
                            Text(String(format: "%.1f s", duration)).monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                    Toggle("Also guard ⌘W (close window)", isOn: $guardClose)
                    Text(helpText)
                        .font(.caption).foregroundStyle(.secondary)
                    Text("Only the keyboard shortcuts are guarded. Quitting from the menu bar, the Dock or Force Quit is never blocked.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Apps") {
                    Picker("Protect", selection: $scope) {
                        Text("All apps except…").tag("allExcept")
                        Text("Only these apps").tag("onlyThese")
                    }
                    .pickerStyle(.segmented)
                }
                if scope == "onlyThese" {
                    InputAppListEditor(title: "Protected apps", storageKey: prefKey("quitguard", "only"))
                } else {
                    InputAppListEditor(title: "Not protected", storageKey: prefKey("quitguard", "except"), defaultValue: "com.apple.finder")
                }
                Section("Quit when the last window closes") {
                    Toggle("Quit apps after their last window is closed", isOn: $quitLastWindow)
                    if quitLastWindow {
                        Picker("Apply to", selection: $lastScope) {
                            Text("Only these apps").tag("onlyThese")
                            Text("All apps except…").tag("allExcept")
                        }
                        .pickerStyle(.segmented)
                    }
                    Text("Apps are asked to quit normally, so unsaved documents still prompt. Windows on other Spaces or minimized keep the app running. Finder is never quit.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if quitLastWindow {
                    if lastScope == "onlyThese" {
                        InputAppListEditor(title: "Quit on last window", storageKey: prefKey("quitguard", "lastOnly"))
                    } else {
                        InputAppListEditor(title: "Keep running", storageKey: prefKey("quitguard", "lastExcept"), defaultValue: "com.apple.finder")
                    }
                }
            }
            .formStyle(.grouped)
        }
    }
}
