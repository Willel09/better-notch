import AppKit
import CoreGraphics

private func keyboardTweaksCallback(_ proxy: CGEventTapProxy, _ type: CGEventType, _ event: CGEvent, _ refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let tweaks = Unmanaged<KeyboardTweaks>.fromOpaque(refcon).takeUnretainedValue()
    let swallow: Bool = MainActor.assumeIsolated { tweaks.handle(type: type, event: event) }
    return swallow ? nil : Unmanaged.passUnretained(event)
}

/// Which physical key acts as the "super" modifier (⌃⌥⇧⌘ at once).
enum KeyboardSuperKey: String, CaseIterable, Identifiable {
    case rightCommand, rightOption, rightControl, rightShift
    var id: String { rawValue }
    var label: String {
        switch self {
        case .rightCommand: "Right ⌘ Command"
        case .rightOption: "Right ⌥ Option"
        case .rightControl: "Right ⌃ Control"
        case .rightShift: "Right ⇧ Shift"
        }
    }
    var keyCode: Int64 {
        switch self {
        case .rightCommand: 54
        case .rightOption: 61
        case .rightControl: 62
        case .rightShift: 60
        }
    }
    /// Device-dependent bit (NX_DEVICER*KEYMASK) that tells us this exact key is down.
    var deviceMask: UInt64 {
        switch self {
        case .rightCommand: 0x10
        case .rightOption: 0x40
        case .rightControl: 0x2000
        case .rightShift: 0x04
        }
    }
}

/// Keyboard debounce (drops chattering repeats of a key from faulty switches) and a super modifier.
/// Only key codes and timestamps of the last release are kept in memory — never typed text.
/// Only hardware events are touched, so synthetic input (snippets, automation) is never filtered.
@MainActor
final class KeyboardTweaks {
    var debounceEnabled = false
    var debounceMs: Double = 40
    var superEnabled = false
    var superKey: KeyboardSuperKey = .rightCommand
    var excluded: [String] = []

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var lastUp: [Int64: UInt64] = [:]
    private var swallowedUps = Set<Int64>()
    private var superDown = false
    private(set) var droppedCount = 0

    var isRunning: Bool { tap != nil }

    func start() {
        guard tap == nil, AXIsProcessTrusted() else { return }
        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue) | (1 << CGEventType.flagsChanged.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: mask, callback: keyboardTweaksCallback, userInfo: refcon) else { return }
        tap = t
        let s = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0)
        source = s
        CFRunLoopAddSource(CFRunLoopGetMain(), s, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
    }

    func stop() {
        if let t = tap { CGEvent.tapEnable(tap: t, enable: false); CFMachPortInvalidate(t) }
        if let s = source { CFRunLoopRemoveSource(CFRunLoopGetMain(), s, .commonModes) }
        tap = nil; source = nil
        lastUp.removeAll(); swallowedUps.removeAll(); superDown = false
    }

    fileprivate func handle(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            return false
        }
        if event.getIntegerValueField(.eventSourceUserData) == MouseActionRunner.marker { return false }
        let fromHardware = event.getIntegerValueField(.eventSourceStateID) == Int64(CGEventSourceStateID.hidSystemState.rawValue)
        let key = event.getIntegerValueField(.keyboardEventKeycode)

        if type == .flagsChanged {
            if superEnabled && key == superKey.keyCode {
                superDown = event.flags.rawValue & superKey.deviceMask != 0
            }
            if !superEnabled { superDown = false }
            return false
        }

        if let front = InputAppList.frontmostID(), excluded.contains(front) {
            if type == .keyUp { swallowedUps.remove(key) }
            return false
        }

        if type == .keyUp {
            if swallowedUps.remove(key) != nil { return true }
            if fromHardware { lastUp[key] = event.timestamp }
            applySuper(event)
            return false
        }

        // keyDown
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        if debounceEnabled, fromHardware, !isRepeat, let up = lastUp[key] {
            let elapsed = Double(event.timestamp &- up) / 1_000_000
            if elapsed >= 0 && elapsed < debounceMs {
                swallowedUps.insert(key)
                droppedCount &+= 1
                return true
            }
        }
        applySuper(event)
        return false
    }

    private func applySuper(_ event: CGEvent) {
        guard superEnabled else { return }
        // Trust the device bit carried by the event itself so a missed modifier release can never leave the super key stuck.
        superDown = event.flags.rawValue & superKey.deviceMask != 0
        guard superDown else { return }
        event.flags.formUnion([.maskCommand, .maskAlternate, .maskControl, .maskShift])
    }
}
