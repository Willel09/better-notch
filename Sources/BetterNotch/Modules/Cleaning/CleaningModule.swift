import SwiftUI
import AppKit
import CoreGraphics
import QuartzCore

private let cleaningKeyEscape: Int64 = 53            // kVK_Escape
private let cleaningHoldSeconds: CFTimeInterval = 2  // hold Esc this long to leave
private let cleaningSystemDefinedType: UInt64 = 14   // NX_SYSDEFINED: media and special keys

private func cleaningTimeout(_ setting: Int, lockClicks: Bool) -> Int? {
    if setting == 0 { return lockClicks ? 600 : nil }
    return min(600, max(30, setting))
}

private func cleaningTapCallback(_ proxy: CGEventTapProxy, _ type: CGEventType, _ event: CGEvent, _ refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let module = Unmanaged<CleaningModule>.fromOpaque(refcon).takeUnretainedValue()
    let swallow: Bool = MainActor.assumeIsolated { module.handleTap(type: type, event: event) }
    return swallow ? nil : Unmanaged.passUnretained(event)
}

/// Drives the overlay views. Updated on the main actor by the module's tick timer.
@MainActor
private final class CleaningOverlayState: ObservableObject {
    @Published var progress: Double = 0      // Esc hold, 0...1
    @Published var secondsLeft: Int? = nil  // auto-exit countdown
    @Published var showDone = false
    var onDone: () -> Void = {}
}

private final class CleaningOverlayHost<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
final class CleaningModule: NotchModule, ObservableObject {
    let id = "cleaning"
    let title = "Cleaning Mode"
    let symbol = "sparkles.rectangle.stack"
    let category = ModuleCategory.utilities
    let summary = "Lock the keyboard and trackpad clicks while you wipe your Mac."
    let hasNotchTab = false
    var permissions: [PermissionKind] { [.accessibility] }

    /// Live preferences, read when a session starts.
    @AppStorage(prefKey("cleaning", "lockClicks")) var lockClicks = false
    @AppStorage(prefKey("cleaning", "blackScreen")) var blackScreen = true
    /// Zero disables auto-exit unless clicks are also locked.
    @AppStorage(prefKey("cleaning", "timeoutSeconds")) var timeoutSeconds = 60

    @Published private(set) var isActive = false

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var tickTimer: Timer?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var overlayWindows: [NSWindow] = []
    private let overlayState = CleaningOverlayState()

    // Session snapshot (taken at start so settings changes don't affect a running session)
    private var sessionBlack = true
    private var sessionLockClicks = false
    private var endAt: Date?
    private var uptimeDeadline: CFTimeInterval?
    private var escDownAt: CFTimeInterval?
    private var tapFailed = false
    private var escapeReleasePending = false
    private var enabled = false

    // MARK: lifecycle

    func start() { enabled = true }

    func stop() {
        enabled = false
        stopCleaning()
    }

    // MARK: session

    func startCleaning() {
        guard enabled, !isActive else { return }
        guard Permissions.isGranted(.accessibility) else {
            explainAccessibility()
            return
        }
        let lock = lockClicks
        guard installTap(lockClicks: lock) else {
            let a = NSAlert()
            a.messageText = "Cleaning Mode couldn't start"
            a.informativeText = "macOS wouldn't let Better Notch block input. Check Accessibility access in System Settings, then try again."
            NSApp.activate(ignoringOtherApps: true)
            a.runModal()
            return
        }

        sessionBlack = blackScreen
        sessionLockClicks = lock
        tapFailed = false
        escapeReleasePending = false
        escDownAt = nil
        let timeout = cleaningTimeout(timeoutSeconds, lockClicks: lock)
        endAt = timeout.map { Date().addingTimeInterval(TimeInterval($0)) }
        uptimeDeadline = timeout.map { CACurrentMediaTime() + TimeInterval($0) }
        overlayState.progress = 0
        overlayState.secondsLeft = timeout
        overlayState.showDone = !lock
        overlayState.onDone = { [weak self] in self?.stopCleaning() }
        isActive = true

        rebuildOverlays()
        guard isActive else { return }

        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        tickTimer = timer
        observe(.default, NSApplication.didChangeScreenParametersNotification) { [weak self] in self?.rebuildOverlays() }
        let workspace = NSWorkspace.shared.notificationCenter
        for event in [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification,
                      NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            observe(workspace, event) { [weak self] in self?.stopCleaning() }
        }
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(sessionLocked(_:)),
            name: Notification.Name("com.apple.screenIsLocked"), object: nil)
    }

    @objc private func sessionLocked(_ notification: Notification) { stopCleaning() }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, action: @escaping @MainActor () -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { action() }
        }
        observers.append((center, token))
    }

    func stopCleaning() {
        guard isActive || tap != nil || !overlayWindows.isEmpty else { return }
        isActive = false
        tickTimer?.invalidate(); tickTimer = nil
        for (center, token) in observers { center.removeObserver(token) }
        observers.removeAll()
        DistributedNotificationCenter.default().removeObserver(self)
        removeTap()
        closeOverlays()
        escDownAt = nil
        endAt = nil
        uptimeDeadline = nil
    }

    private func tick() {
        guard isActive else { return }
        // A disabled tap is a loss of control, so exit rather than re-locking input.
        guard !tapFailed, let tap, CGEvent.tapIsEnabled(tap: tap) else {
            stopCleaning()
            return
        }

        if let down = escDownAt {
            let p = min(1, (CACurrentMediaTime() - down) / cleaningHoldSeconds)
            overlayState.progress = p
            if p >= 1 { escapeReleasePending = true }
        } else if overlayState.progress != 0 {
            overlayState.progress = 0
        }

        if let endAt, let uptimeDeadline {
            let left = min(endAt.timeIntervalSinceNow, uptimeDeadline - CACurrentMediaTime())
            if left <= 0 { stopCleaning(); return }
            let seconds = Int(ceil(min(600, left)))
            if overlayState.secondsLeft != seconds { overlayState.secondsLeft = seconds }
        }
    }

    // MARK: event tap

    private func installTap(lockClicks: Bool) -> Bool {
        var mask: CGEventMask = (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)
            | (1 << cleaningSystemDefinedType)
        if lockClicks {
            let mouse: [CGEventType] = [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
                                        .otherMouseDown, .otherMouseUp, .scrollWheel,
                                        .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
            for t in mouse { mask |= (1 << t.rawValue) }
        }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: mask, callback: cleaningTapCallback, userInfo: refcon) else { return false }
        guard let s = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0) else {
            CFMachPortInvalidate(t)
            return false
        }
        tap = t
        source = s
        CFRunLoopAddSource(CFRunLoopGetMain(), s, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        return true
    }

    private func removeTap() {
        if let t = tap { CGEvent.tapEnable(tap: t, enable: false); CFMachPortInvalidate(t) }
        if let s = source { CFRunLoopRemoveSource(CFRunLoopGetMain(), s, .commonModes) }
        tap = nil
        source = nil
    }

    /// Returns true to swallow the event. Every event the tap listens to is swallowed while a session runs.
    fileprivate func handleTap(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            tapFailed = true
            return false
        }
        guard isActive, !tapFailed else { return false }

        switch type {
        case .keyDown:
            if event.getIntegerValueField(.keyboardEventKeycode) == cleaningKeyEscape,
               event.getIntegerValueField(.keyboardEventAutorepeat) == 0,
               escDownAt == nil {
                escDownAt = CACurrentMediaTime()
            }
        case .keyUp:
            if event.getIntegerValueField(.keyboardEventKeycode) == cleaningKeyEscape {
                if escapeReleasePending || escDownAt.map({ CACurrentMediaTime() - $0 >= cleaningHoldSeconds }) == true {
                    // Finish on key-up so Escape repeats never reach the app underneath.
                    tapFailed = true
                }
                escDownAt = nil
            }
        default:
            break
        }
        return true
    }

    // MARK: overlay windows

    private func rebuildOverlays() {
        guard isActive else { return }
        closeOverlays()
        if sessionBlack {
            let shield = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
            for screen in NSScreen.screens {
                overlayWindows.append(makeWindow(frame: screen.frame, level: shield, opaque: true,
                                                 content: CleaningBlackView(state: overlayState)))
            }
        } else if let screen = pillScreen() {
            let width: CGFloat = 380
            let height: CGFloat = 52
            let frame = NSRect(x: screen.frame.midX - width / 2,
                               y: screen.visibleFrame.maxY - height - 8,
                               width: width, height: height)
            overlayWindows.append(makeWindow(frame: frame, level: .statusBar, opaque: false,
                                              content: CleaningPillView(state: overlayState)))
        }
        if overlayWindows.isEmpty { stopCleaning() }
    }

    private func makeWindow<V: View>(frame: NSRect, level: NSWindow.Level, opaque: Bool, content: V) -> NSWindow {
        let w = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        w.hidesOnDeactivate = false
        w.becomesKeyOnlyIfNeeded = true
        w.level = level
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        w.isOpaque = opaque
        w.backgroundColor = opaque ? .black : .clear
        w.hasShadow = !opaque
        w.isReleasedWhenClosed = false
        w.ignoresMouseEvents = sessionLockClicks
        w.contentView = CleaningOverlayHost(rootView: content)
        w.orderFrontRegardless()
        return w
    }

    private func closeOverlays() {
        for w in overlayWindows { w.orderOut(nil); w.close() }
        overlayWindows.removeAll()
    }

    /// The built-in display with the notch if there is one, otherwise the main screen.
    private func pillScreen() -> NSScreen? {
        NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main ?? NSScreen.screens.first
    }

    // MARK: alerts

    private func explainAccessibility() {
        let a = NSAlert()
        a.messageText = "Accessibility access is needed"
        a.informativeText = "Cleaning Mode blocks keyboard and mouse input, which macOS only allows with Accessibility access. Grant it in System Settings, then start Cleaning Mode again."
        a.addButton(withTitle: "Open Settings")
        a.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        if a.runModal() == .alertFirstButtonReturn { Permissions.request(.accessibility) }
    }

    // MARK: quick actions & settings

    func quickActions() -> [QuickAction] {
        if isActive {
            return [QuickAction(id: "cleaning.stop", title: "Stop Cleaning Mode", symbol: "stop.circle",
                                keywords: ["cleaning", "unlock", "exit"],
                                perform: { [weak self] in self?.stopCleaning() })]
        }
        return [QuickAction(id: "cleaning.start", title: "Start Cleaning Mode", symbol: symbol,
                            keywords: ["clean", "wipe", "lock", "keyboard", "keys", "clicks"],
                            perform: { [weak self] in self?.startCleaning() })]
    }

    func settingsView() -> AnyView? { AnyView(CleaningSettings(module: self)) }
}

// MARK: - Overlay views

private struct CleaningBlackView: View {
    @ObservedObject var state: CleaningOverlayState

    var body: some View {
        VStack(spacing: 14) {
            Text("Cleaning Mode").font(.system(size: 13, weight: .semibold))
            Text("Hold Esc for 2 seconds, then release to exit.")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.85))
            if let s = state.secondsLeft {
                Text("Auto-exit in \(s)s")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(Theme.secondary)
            }
            NotchBar(value: state.progress, tint: .white.opacity(0.8), height: 4)
                 .frame(width: 240)
                 .accessibilityLabel("Escape hold")
                 .accessibilityValue(state.progress.formatted(.percent.precision(.fractionLength(0))))
            if state.showDone {
                Button("Done") { state.onDone() }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .padding(.top, 10)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
        .environment(\.colorScheme, .dark)
    }
}

private struct CleaningPillView: View {
    @ObservedObject var state: CleaningOverlayState

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles.rectangle.stack")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text("Hold Esc 2s, then release")
                    .font(.system(size: 12, weight: .semibold))
                if let s = state.secondsLeft {
                    Text("Auto-exit in \(s)s")
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(Theme.secondary)
                }
            }
            if state.progress > 0 {
                NotchBar(value: state.progress, height: 3)
                    .frame(width: 60)
                    .accessibilityLabel("Escape hold")
                    .accessibilityValue(state.progress.formatted(.percent.precision(.fractionLength(0))))
            }
            Spacer(minLength: 0)
            if state.showDone {
                Button("Done") { state.onDone() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Capsule().fill(Color.black.opacity(0.92)))
        .overlay(Capsule().stroke(Theme.stroke, lineWidth: 0.5))
        .environment(\.colorScheme, .dark)
    }
}

// MARK: - Settings

private struct CleaningSettings: View {
    @ObservedObject var module: CleaningModule
    @State private var granted = Permissions.isGranted(.accessibility)

    var body: some View {
        Form {
            if !granted {
                Section {
                    PermissionNeededView(kind: .accessibility).notchStyle()
                        .background(RoundedRectangle(cornerRadius: Theme.radius).fill(.black))
                        .frame(height: 150)
                }
            }
            Section("Cleaning") {
                if module.isActive {
                    Button("Stop Cleaning Mode") { module.stopCleaning() }
                } else {
                    Button("Start Cleaning Mode") { module.startCleaning() }
                }
                Toggle("Lock mouse clicks and scrolling", isOn: $module.lockClicks)
                Toggle("Black screen on every display", isOn: $module.blackScreen)
                Picker("Auto-exit after", selection: $module.timeoutSeconds) {
                    Text(module.lockClicks ? "10 minutes (safety limit)" : "Never").tag(0)
                    Text("30 seconds").tag(30)
                    Text("1 minute").tag(60)
                    Text("2 minutes").tag(120)
                    Text("5 minutes").tag(300)
                }
            }
            Section {
                Text("Hold Esc for 2 seconds and release to exit. If clicks are unlocked, you can also click Done. Cleaning Mode ends when the Mac locks or sleeps. Settings apply to the next session.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear { granted = Permissions.isGranted(.accessibility) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            granted = Permissions.isGranted(.accessibility)
        }
    }
}
