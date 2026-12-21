import SwiftUI
import AppKit
import CoreGraphics
import QuartzCore

private let cleaningKeyEscape: Int64 = 53            // kVK_Escape
private let cleaningHoldSeconds: CFTimeInterval = 2  // hold Esc this long to leave
private let cleaningSystemDefinedType: UInt64 = 14   // NX_SYSDEFINED: media and special keys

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
    /// Seconds until the session exits on its own. 0 = never.
    @AppStorage(prefKey("cleaning", "timeoutSeconds")) var timeoutSeconds = 60

    @Published private(set) var isActive = false

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var tickTimer: Timer?
    private var screenObserver: NSObjectProtocol?
    private var overlayWindows: [NSWindow] = []
    private let overlayState = CleaningOverlayState()

    // Session snapshot (taken at start so settings changes don't affect a running session)
    private var sessionBlack = true
    private var sessionLockClicks = false
    private var endAt: CFTimeInterval?
    private var escDownAt: CFTimeInterval?

    // MARK: lifecycle

    /// Nothing runs until the user starts a session.
    func start() {}

    func stop() { stopCleaning() }

    // MARK: session

    func startCleaning() {
        guard !isActive else { return }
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
        escDownAt = nil
        let timeout = timeoutSeconds
        endAt = timeout > 0 ? CACurrentMediaTime() + TimeInterval(timeout) : nil
        overlayState.progress = 0
        overlayState.secondsLeft = timeout > 0 ? timeout : nil
        overlayState.onDone = { [weak self] in self?.stopCleaning() }
        isActive = true

        rebuildOverlays()

        tickTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.rebuildOverlays() }
        }
    }

    func stopCleaning() {
        guard isActive || tap != nil || !overlayWindows.isEmpty else { return }
        isActive = false
        tickTimer?.invalidate(); tickTimer = nil
        if let o = screenObserver { NotificationCenter.default.removeObserver(o); screenObserver = nil }
        removeTap()
        closeOverlays()
        escDownAt = nil
        endAt = nil
    }

    private func tick() {
        guard isActive else { return }
        // The system can disable a tap that is slow to answer; turn it back on.
        if let t = tap, !CGEvent.tapIsEnabled(tap: t) { CGEvent.tapEnable(tap: t, enable: true) }

        let now = CACurrentMediaTime()
        if let down = escDownAt {
            let p = min(1, (now - down) / cleaningHoldSeconds)
            overlayState.progress = p
            if p >= 1 { stopCleaning(); return }
        } else if overlayState.progress != 0 {
            overlayState.progress = 0
        }

        if let endAt {
            let left = endAt - now
            if left <= 0 { stopCleaning(); return }
            overlayState.secondsLeft = Int(ceil(left))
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
                                        .otherMouseDown, .otherMouseUp, .scrollWheel]
            for t in mouse { mask |= (1 << t.rawValue) }
        }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: mask, callback: cleaningTapCallback, userInfo: refcon) else { return false }
        tap = t
        let s = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0)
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
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            return false
        }
        guard isActive else { return false }

        switch type {
        case .keyDown:
            if event.getIntegerValueField(.keyboardEventKeycode) == cleaningKeyEscape,
               event.getIntegerValueField(.keyboardEventAutorepeat) == 0,
               escDownAt == nil {
                escDownAt = CACurrentMediaTime()
            }
        case .keyUp:
            if event.getIntegerValueField(.keyboardEventKeycode) == cleaningKeyEscape {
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
    }

    private func makeWindow<V: View>(frame: NSRect, level: NSWindow.Level, opaque: Bool, content: V) -> NSWindow {
        let w = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        w.level = level
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        w.isOpaque = opaque
        w.backgroundColor = opaque ? .black : .clear
        w.hasShadow = !opaque
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(rootView: content)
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
            return [QuickAction(id: "cleaning.stop", title: "Stop Cleaning Mode", symbol: symbol,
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
            Text("Cleaning — hold Esc for 2 seconds to exit")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(.white.opacity(0.85))
            if let s = state.secondsLeft {
                Text("Auto-exit in \(s)s")
                    .font(.system(size: 14, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.5))
            }
            NotchBar(value: state.progress, tint: .white.opacity(0.8), height: 4)
                .frame(width: 240)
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
                Text("Cleaning · hold Esc 2s to exit")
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
                    PermissionNeededView(kind: .accessibility)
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
                    Text("Never").tag(0)
                    Text("30 seconds").tag(30)
                    Text("1 minute").tag(60)
                    Text("2 minutes").tag(120)
                    Text("5 minutes").tag(300)
                }
            }
            Section {
                Text("The keyboard and media keys are always locked. Hold Esc for 2 seconds to exit. With clicks unlocked, use the Done button to exit.")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.secondary)
            }
        }
        .formStyle(.grouped)
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
            granted = Permissions.isGranted(.accessibility)
        }
    }
}
