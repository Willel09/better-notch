import SwiftUI
import AppKit
import CoreGraphics

private let mouseMarker: Int64 = MouseActionRunner.marker

private func mouseTapCallback(_ proxy: CGEventTapProxy, _ type: CGEventType, _ event: CGEvent, _ refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let module = Unmanaged<MouseModule>.fromOpaque(refcon).takeUnretainedValue()
    let swallow: Bool = MainActor.assumeIsolated { module.handle(type: type, event: event) }
    return swallow ? nil : Unmanaged.passUnretained(event)
}

@MainActor
final class MouseModule: NotchModule, ObservableObject {
    let id = "mouse"
    let title = "Mouse"
    let symbol = "computermouse.fill"
    let category = ModuleCategory.windows
    let summary = "Mouse scrolling, button mapping, pointer speed, focus follows pointer, click and key debounce, super key."
    let hasNotchTab = false
    var permissions: [PermissionKind] { [.accessibility] }

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var tapMask: CGEventMask = 0
    private var retryTimer: Timer?
    private var swallowedButtons = Set<Int64>()
    private var defaultsObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var speedTimer: Timer?
    private var running = false
    private var lastAppliedSpeed: Double?

    private let focusFollower = MouseFocusFollower()
    private let keyboard = KeyboardTweaks()

    // Click debounce state (per button number).
    private var lastClickUp: [Int64: UInt64] = [:]
    private var swallowedClickUps = Set<Int64>()
    @Published fileprivate private(set) var droppedClicks = 0

    // Smooth scrolling animation
    private struct Anim {
        var start: CFTimeInterval
        var totalX: Double
        var totalY: Double
        var doneX = 0.0
        var doneY = 0.0
    }
    private var anims: [Anim] = []
    private var animTimer: Timer?
    private var remX = 0.0, remY = 0.0
    private var animFlags: CGEventFlags = []
    private let animDuration: CFTimeInterval = 0.15
    private let pixelsPerLine = 40.0

    // MARK: prefs (live)
    private var d: UserDefaults { .standard }
    private func pref(_ k: String) -> String { prefKey(id, k) }
    private func bool(_ k: String, _ def: Bool = false) -> Bool { d.object(forKey: pref(k)) == nil ? def : d.bool(forKey: pref(k)) }
    private func num(_ k: String, _ def: Double) -> Double { d.object(forKey: pref(k)) as? Double ?? def }
    private var excluded: [String] { InputAppList.parse(d.string(forKey: pref("excluded")) ?? "") }

    // MARK: lifecycle

    func start() {
        guard !running else { return }
        running = true
        // A previous session may have ended without restoring the pointer speed (crash, force quit).
        if !bool("speedOverride") { MouseSpeed.restore() }
        defaultsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reconfigure() }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applySpeed() }
        }
        reconfigure()
        retryTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.reconfigure()
                if self.tap != nil && (self.keyboard.isRunning || !self.wantsKeyboard) {
                    self.retryTimer?.invalidate(); self.retryTimer = nil
                }
            }
        }
    }

    func stop() {
        running = false
        retryTimer?.invalidate(); retryTimer = nil
        animTimer?.invalidate(); animTimer = nil
        speedTimer?.invalidate(); speedTimer = nil
        lastAppliedSpeed = nil
        if let o = defaultsObserver { NotificationCenter.default.removeObserver(o); defaultsObserver = nil }
        if let o = wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(o); wakeObserver = nil }
        anims.removeAll(); remX = 0; remY = 0
        swallowedButtons.removeAll()
        lastClickUp.removeAll(); swallowedClickUps.removeAll()
        focusFollower.stop()
        keyboard.stop()
        MouseSpeed.restore()
        removeTap()
    }

    private var wantsKeyboard: Bool { bool("keyDebounce") || bool("superKey") }

    /// Applies preference changes live: rebuilds the tap when the needed events change,
    /// starts or stops the focus follower, keyboard tap and speed override.
    private func reconfigure() {
        guard running else { return }
        let mask = desiredMask()
        if tap != nil && mask != tapMask { removeTap() }
        installTap()

        focusFollower.delay = max(0.05, num("focusDelay", 0.3))
        focusFollower.excluded = excluded
        if bool("focusFollows") { focusFollower.start() } else { focusFollower.stop() }

        keyboard.debounceEnabled = bool("keyDebounce")
        keyboard.debounceMs = max(5, num("keyDebounceMs", 40))
        keyboard.superEnabled = bool("superKey")
        keyboard.superKey = KeyboardSuperKey(rawValue: d.string(forKey: pref("superKeyChoice")) ?? "") ?? .rightCommand
        keyboard.excluded = excluded
        if wantsKeyboard { keyboard.start() } else { keyboard.stop() }

        if bool("speedOverride") {
            if speedTimer == nil {
                applySpeed()
                // Re-apply when a mouse is reconnected or the system resets HID parameters.
                speedTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
                    Task { @MainActor in self?.applySpeed() }
                }
            } else if lastAppliedSpeed != min(3, max(0, num("speed", 1.0))) {
                // reconfigure() runs on every UserDefaults change; only touch the HID driver when the value changed.
                applySpeed()
            }
        } else if speedTimer != nil {
            speedTimer?.invalidate(); speedTimer = nil
            lastAppliedSpeed = nil
            MouseSpeed.restore()
        }
    }

    private func applySpeed() {
        guard running, bool("speedOverride") else { return }
        let value = min(3, max(0, num("speed", 1.0)))
        lastAppliedSpeed = value
        MouseSpeed.apply(value)
    }

    private func desiredMask() -> CGEventMask {
        var mask: CGEventMask = (1 << CGEventType.scrollWheel.rawValue) | (1 << CGEventType.otherMouseDown.rawValue) | (1 << CGEventType.otherMouseUp.rawValue)
        if bool("clickDebounce") {
            for t in [CGEventType.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp] { mask |= 1 << t.rawValue }
        }
        return mask
    }

    private func installTap() {
        guard tap == nil, AXIsProcessTrusted() else { return }
        let mask = desiredMask()
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: mask, callback: mouseTapCallback, userInfo: refcon) else { return }
        tap = t
        tapMask = mask
        let s = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0)
        source = s
        CFRunLoopAddSource(CFRunLoopGetMain(), s, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
    }

    private func removeTap() {
        if let t = tap { CGEvent.tapEnable(tap: t, enable: false); CFMachPortInvalidate(t) }
        if let s = source { CFRunLoopRemoveSource(CFRunLoopGetMain(), s, .commonModes) }
        tap = nil; source = nil; tapMask = 0
        swallowedButtons.removeAll(); swallowedClickUps.removeAll()
    }

    // MARK: events — returns true to swallow

    fileprivate func handle(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            return false
        }
        if event.getIntegerValueField(.eventSourceUserData) == mouseMarker { return false }

        // Debounce runs before the app exclusion check only for the matching up event,
        // so a swallowed press never leaves an orphan release behind.
        switch type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseUp, .rightMouseUp, .otherMouseUp:
            if debounce(type: type, event: event) { return true }
        default: break
        }

        // A release that belongs to a swallowed press is always swallowed, even if the frontmost app changed.
        if type == .otherMouseUp, swallowedButtons.remove(event.getIntegerValueField(.mouseEventButtonNumber)) != nil { return true }

        if let front = InputAppList.frontmostID(), excluded.contains(front) { return false }

        switch type {
        case .scrollWheel: return handleScroll(event)
        case .otherMouseDown, .otherMouseUp: return handleButton(type: type, event: event)
        default: return false
        }
    }

    /// Drops a press that arrives within the threshold after the same button's release
    /// (worn switches "double-click"). Synthetic clicks are never touched.
    private func debounce(type: CGEventType, event: CGEvent) -> Bool {
        let b = event.getIntegerValueField(.mouseEventButtonNumber)
        let isUp = type == .leftMouseUp || type == .rightMouseUp || type == .otherMouseUp
        if isUp {
            if swallowedClickUps.remove(b) != nil { return true }
            if bool("clickDebounce") { lastClickUp[b] = event.timestamp }
            return false
        }
        guard bool("clickDebounce"),
              event.getIntegerValueField(.eventSourceStateID) == Int64(CGEventSourceStateID.hidSystemState.rawValue),
              let up = lastClickUp[b] else { return false }
        let ms = Double(event.timestamp &- up) / 1_000_000
        guard ms >= 0, ms < max(5, num("clickDebounceMs", 60)) else { return false }
        swallowedClickUps.insert(b)
        droppedClicks &+= 1
        return true
    }

    private func modifierFlag() -> CGEventFlags? {
        switch d.string(forKey: pref("hModifier")) ?? "option" {
        case "shift": return .maskShift
        case "option": return .maskAlternate
        case "control": return .maskControl
        case "command": return .maskCommand
        default: return nil
        }
    }

    private func handleScroll(_ event: CGEvent) -> Bool {
        // Never touch trackpads / Magic Mouse (continuous) events.
        if event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0 { return false }

        func lines(_ axisFixed: CGEventField, _ axisInt: CGEventField) -> Double {
            let f = event.getDoubleValueField(axisFixed)
            return f != 0 ? f : Double(event.getIntegerValueField(axisInt))
        }
        var v = lines(.scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventDeltaAxis1)
        var h = lines(.scrollWheelEventFixedPtDeltaAxis2, .scrollWheelEventDeltaAxis2)
        if v == 0 && h == 0 { return false }

        var flags = event.flags
        if bool("hScroll"), let m = modifierFlag(), flags.contains(m), v != 0 {
            h += v; v = 0
            flags.remove(m)
        }
        if bool("reverseV") { v = -v }
        if bool("reverseH") { h = -h }
        if bool("linear") {
            let n = max(1, num("linearLines", 3))
            if v != 0 { v = (v > 0 ? 1 : -1) * n }
            if h != 0 { h = (h > 0 ? 1 : -1) * n }
        }

        if bool("smooth") {
            let speed = num("smoothSpeed", 1.0)
            anims.append(Anim(start: CACurrentMediaTime(), totalX: h * pixelsPerLine * speed, totalY: v * pixelsPerLine * speed))
            animFlags = flags
            startAnimTimer()
            return true
        }

        // In-place rewrite.
        set(event, axis: 1, lines: v)
        set(event, axis: 2, lines: h)
        event.flags = flags
        return false
    }

    private func set(_ e: CGEvent, axis: Int, lines: Double) {
        let i = Int64(lines.rounded(lines == 0 ? .toNearestOrAwayFromZero : (lines > 0 ? .up : .down)))
        if axis == 1 {
            e.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: i)
            e.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64((lines * 10).rounded()))
            e.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: lines)
        } else {
            e.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: i)
            e.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64((lines * 10).rounded()))
            e.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: lines)
        }
    }

    // MARK: smooth scrolling

    private func startAnimTimer() {
        guard animTimer == nil else { return }
        let t = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        animTimer = t
    }

    private func tick() {
        let now = CACurrentMediaTime()
        var dx = 0.0, dy = 0.0
        for i in anims.indices {
            let t = min(1, (now - anims[i].start) / animDuration)
            let p = 1 - pow(1 - t, 3)
            let tx = anims[i].totalX * p, ty = anims[i].totalY * p
            dx += tx - anims[i].doneX; dy += ty - anims[i].doneY
            anims[i].doneX = tx; anims[i].doneY = ty
        }
        anims.removeAll { now - $0.start >= animDuration }
        remX += dx; remY += dy
        let ix = Int32(remX.rounded(.towardZero)), iy = Int32(remY.rounded(.towardZero))
        remX -= Double(ix); remY -= Double(iy)
        if ix != 0 || iy != 0 {
            if let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: iy, wheel2: ix, wheel3: 0) {
                e.flags = animFlags
                e.setIntegerValueField(.eventSourceUserData, value: mouseMarker)
                e.post(tap: .cgSessionEventTap)
            }
        }
        if anims.isEmpty {
            animTimer?.invalidate(); animTimer = nil
            remX = 0; remY = 0
        }
    }

    // MARK: button mapping

    private func handleButton(type: CGEventType, event: CGEvent) -> Bool {
        let b = event.getIntegerValueField(.mouseEventButtonNumber)
        if type == .otherMouseUp {
            return swallowedButtons.remove(b) != nil
        }
        guard let slot = MouseButtonSlot(rawValue: Int(b)) else { return false }
        let action = slot.action
        guard action != .passThrough else { return false }
        if action == .custom && Shortcut.load(slot.shortcutKey, default: nil) == nil { return false }
        swallowedButtons.insert(b)
        // Post outside the tap callback so the callback returns quickly.
        DispatchQueue.main.async { MainActor.assumeIsolated { MouseActionRunner.perform(action, slot: slot) } }
        return true
    }

    func settingsView() -> AnyView? { AnyView(MouseSettings(module: self)) }
}

private struct MouseSettings: View {
    @ObservedObject var module: MouseModule
    @StateObject private var trust = InputTrustWatcher()
    @AppStorage(prefKey("mouse", "reverseV")) private var reverseV = false
    @AppStorage(prefKey("mouse", "reverseH")) private var reverseH = false
    @AppStorage(prefKey("mouse", "linear")) private var linear = false
    @AppStorage(prefKey("mouse", "linearLines")) private var linearLines = 3.0
    @AppStorage(prefKey("mouse", "smooth")) private var smooth = false
    @AppStorage(prefKey("mouse", "smoothSpeed")) private var smoothSpeed = 1.0
    @AppStorage(prefKey("mouse", "hScroll")) private var hScroll = false
    @AppStorage(prefKey("mouse", "hModifier")) private var hModifier = "option"
    @AppStorage(prefKey("mouse", "focusFollows")) private var focusFollows = false
    @AppStorage(prefKey("mouse", "focusDelay")) private var focusDelay = 0.3
    @AppStorage(prefKey("mouse", "speedOverride")) private var speedOverride = false
    @AppStorage(prefKey("mouse", "speed")) private var speed = 1.0
    @AppStorage(prefKey("mouse", "clickDebounce")) private var clickDebounce = false
    @AppStorage(prefKey("mouse", "clickDebounceMs")) private var clickDebounceMs = 60.0
    @AppStorage(prefKey("mouse", "keyDebounce")) private var keyDebounce = false
    @AppStorage(prefKey("mouse", "keyDebounceMs")) private var keyDebounceMs = 40.0
    @AppStorage(prefKey("mouse", "superKey")) private var superKey = false
    @AppStorage(prefKey("mouse", "superKeyChoice")) private var superKeyChoice = KeyboardSuperKey.rightCommand.rawValue
    @State private var speedError: String?

    var body: some View {
        if !trust.trusted {
            PermissionNeededView(kind: .accessibility).frame(minHeight: 200)
        } else {
            Form {
                Section("Direction (mouse wheel only — trackpads are untouched)") {
                    Toggle("Reverse vertical scrolling", isOn: $reverseV)
                    Toggle("Reverse horizontal scrolling", isOn: $reverseH)
                }
                Section("Wheel behavior") {
                    Toggle("Linear scrolling (ignore acceleration)", isOn: $linear)
                    if linear {
                        Stepper(value: $linearLines, in: 1...20, step: 1) {
                            Text("Lines per notch: \(Int(linearLines))")
                        }
                    }
                    Toggle("Smooth scrolling", isOn: $smooth)
                    if smooth {
                        HStack {
                            Slider(value: $smoothSpeed, in: 0.3...3.0) { Text("Speed") }
                            Text(String(format: "%.1f×", smoothSpeed)).monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                }
                Section("Horizontal scroll") {
                    Toggle("Scroll sideways while holding a key", isOn: $hScroll)
                    if hScroll {
                        Picker("Modifier", selection: $hModifier) {
                            Text("⌥ Option").tag("option")
                            Text("⇧ Shift").tag("shift")
                            Text("⌃ Control").tag("control")
                            Text("⌘ Command").tag("command")
                        }
                    }
                }
                Section("Buttons") {
                    ForEach(MouseButtonSlot.allCases) { slot in
                        MouseButtonRow(slot: slot)
                    }
                    Text("Mission Control, App Exposé and Show desktop use macOS's own Mission Control, so they work even when their keyboard shortcuts are off.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Pointer speed") {
                    Toggle("Override mouse tracking speed", isOn: $speedOverride)
                    if speedOverride {
                        HStack {
                            Slider(value: $speed, in: 0...3, step: 0.05) { Text("Speed") }
                            Text(String(format: "%.2f", speed)).monospacedDigit().foregroundStyle(.secondary)
                        }
                        if let speedError {
                            Label(speedError, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.caption)
                        }
                    }
                    Text("Applies to mice only, for this login session. Your own System Settings value is restored when this is turned off or the module stops.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .onChange(of: speedOverride) { refreshSpeedError() }
                .onChange(of: speed) { refreshSpeedError() }
                Section("Focus follows pointer") {
                    Toggle("Focus the window under the pointer", isOn: $focusFollows)
                    if focusFollows {
                        HStack {
                            Slider(value: $focusDelay, in: 0.1...1.5, step: 0.05) { Text("Delay") }
                            Text(String(format: "%.2f s", focusDelay)).monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                    Text("The pointer must rest on a window, with no button or modifier held. The menu bar, Dock and floating panels never take focus. macOS has no public way to focus without raising, so the window also comes to the front.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Debounce") {
                    Toggle("Ignore accidental double clicks", isOn: $clickDebounce)
                    if clickDebounce {
                        HStack {
                            Slider(value: $clickDebounceMs, in: 20...150, step: 5) { Text("Window") }
                            Text("\(Int(clickDebounceMs)) ms").monospacedDigit().foregroundStyle(.secondary)
                        }
                        if module.droppedClicks > 0 {
                            Text("Filtered \(module.droppedClicks) bounced clicks since launch.").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Toggle("Ignore chattering key presses", isOn: $keyDebounce)
                    if keyDebounce {
                        HStack {
                            Slider(value: $keyDebounceMs, in: 10...120, step: 5) { Text("Window") }
                            Text("\(Int(keyDebounceMs)) ms").monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                    Text("A press that follows the release of the same button or key faster than this is dropped. Only physical input is filtered; nothing you type is stored.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Super key") {
                    Toggle("Turn a key into ⌃⌥⇧⌘", isOn: $superKey)
                    if superKey {
                        Picker("Key", selection: $superKeyChoice) {
                            ForEach(KeyboardSuperKey.allCases) { Text($0.label).tag($0.rawValue) }
                        }
                    }
                    Text("While held, every key you press gets all four modifiers, so shortcuts like ⌃⌥⇧⌘K never clash with apps.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                InputAppListEditor(title: "Excluded apps", storageKey: prefKey("mouse", "excluded"))
            }
            .formStyle(.grouped)
            .onAppear(perform: refreshSpeedError)
        }
    }

    private func refreshSpeedError() {
        // The module applies the change on the next main-queue turn; read the result after it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            MainActor.assumeIsolated { speedError = speedOverride ? MouseSpeed.lastError : nil }
        }
    }
}

private struct MouseButtonRow: View {
    let slot: MouseButtonSlot
    @AppStorage private var raw: String

    init(slot: MouseButtonSlot) {
        self.slot = slot
        _raw = AppStorage(wrappedValue: slot.defaultAction.rawValue, slot.actionKey)
    }

    var body: some View {
        Picker(slot.label, selection: $raw) {
            ForEach(MouseButtonAction.allCases) { Text($0.label).tag($0.rawValue) }
        }
        if raw == MouseButtonAction.custom.rawValue {
            LabeledContent("Shortcut for \(slot.label.lowercased())") {
                ShortcutRecorder(key: slot.shortcutKey)
            }
        }
    }
}
