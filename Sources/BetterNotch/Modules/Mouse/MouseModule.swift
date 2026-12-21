import SwiftUI
import AppKit
import CoreGraphics

private let mouseMarker: Int64 = 0x42_4E_4D_53 // "BNMS"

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
    let summary = "Mouse-only scroll direction, linear and smooth scrolling, side buttons for back/forward."
    let hasNotchTab = false
    var permissions: [PermissionKind] { [.accessibility] }

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var retryTimer: Timer?
    private var swallowedButtons = Set<Int64>()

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
        installTap()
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
        animTimer?.invalidate(); animTimer = nil
        anims.removeAll(); remX = 0; remY = 0
        swallowedButtons.removeAll()
        removeTap()
    }

    private func installTap() {
        guard tap == nil, AXIsProcessTrusted() else { return }
        let mask: CGEventMask = (1 << CGEventType.scrollWheel.rawValue) | (1 << CGEventType.otherMouseDown.rawValue) | (1 << CGEventType.otherMouseUp.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: mask, callback: mouseTapCallback, userInfo: refcon) else { return }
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

    // MARK: events — returns true to swallow

    fileprivate func handle(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            return false
        }
        if event.getIntegerValueField(.eventSourceUserData) == mouseMarker { return false }
        if let front = InputAppList.frontmostID(), excluded.contains(front) { return false }

        switch type {
        case .scrollWheel: return handleScroll(event)
        case .otherMouseDown, .otherMouseUp: return handleButton(type: type, event: event)
        default: return false
        }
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

    // MARK: side buttons

    private func handleButton(type: CGEventType, event: CGEvent) -> Bool {
        let b = event.getIntegerValueField(.mouseEventButtonNumber)
        guard bool("sideButtons", true), b == 3 || b == 4 else { return false }
        if type == .otherMouseUp {
            return swallowedButtons.remove(b) != nil
        }
        swallowedButtons.insert(b)
        let key: CGKeyCode = b == 3 ? 33 : 30 // [ and ]
        for down in [true, false] {
            if let e = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down) {
                e.flags = .maskCommand
                e.setIntegerValueField(.eventSourceUserData, value: mouseMarker)
                e.post(tap: .cgSessionEventTap)
            }
        }
        return true
    }

    func settingsView() -> AnyView? { AnyView(MouseSettings()) }
}

private struct MouseSettings: View {
    @StateObject private var trust = InputTrustWatcher()
    @AppStorage(prefKey("mouse", "reverseV")) private var reverseV = false
    @AppStorage(prefKey("mouse", "reverseH")) private var reverseH = false
    @AppStorage(prefKey("mouse", "linear")) private var linear = false
    @AppStorage(prefKey("mouse", "linearLines")) private var linearLines = 3.0
    @AppStorage(prefKey("mouse", "smooth")) private var smooth = false
    @AppStorage(prefKey("mouse", "smoothSpeed")) private var smoothSpeed = 1.0
    @AppStorage(prefKey("mouse", "hScroll")) private var hScroll = false
    @AppStorage(prefKey("mouse", "hModifier")) private var hModifier = "option"
    @AppStorage(prefKey("mouse", "sideButtons")) private var sideButtons = true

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
                    Toggle("Side buttons: back (⌘[) and forward (⌘])", isOn: $sideButtons)
                }
                InputAppListEditor(title: "Excluded apps", storageKey: prefKey("mouse", "excluded"))
            }
            .formStyle(.grouped)
        }
    }
}
