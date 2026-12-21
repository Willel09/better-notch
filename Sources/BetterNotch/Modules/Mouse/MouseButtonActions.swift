import AppKit
import Carbon.HIToolbox
import CoreGraphics

/// What an extra mouse button does. Raw values are persisted.
enum MouseButtonAction: String, CaseIterable, Identifiable {
    case passThrough
    case back
    case forward
    case missionControl
    case appWindows
    case showDesktop
    case spaceLeft
    case spaceRight
    case playPause
    case copy
    case paste
    case newTab
    case closeTab
    case custom

    var id: String { rawValue }

    var label: String {
        switch self {
        case .passThrough: "Default (pass through)"
        case .back: "Back (⌘[)"
        case .forward: "Forward (⌘])"
        case .missionControl: "Mission Control"
        case .appWindows: "App windows (App Exposé)"
        case .showDesktop: "Show desktop"
        case .spaceLeft: "Previous Space (⌃←)"
        case .spaceRight: "Next Space (⌃→)"
        case .playPause: "Play / pause media"
        case .copy: "Copy (⌘C)"
        case .paste: "Paste (⌘V)"
        case .newTab: "New tab (⌘T)"
        case .closeTab: "Close tab or window (⌘W)"
        case .custom: "Custom shortcut…"
        }
    }
}

/// Mouse buttons that can be remapped: CGEvent button numbers 2 (middle), 3 and 4 (side), 5 and 6 (extra).
enum MouseButtonSlot: Int, CaseIterable, Identifiable {
    case middle = 2, back = 3, forward = 4, extra5 = 5, extra6 = 6
    var id: Int { rawValue }
    var label: String {
        switch self {
        case .middle: "Middle button"
        case .back: "Button 4 (side, back)"
        case .forward: "Button 5 (side, forward)"
        case .extra5: "Button 6"
        case .extra6: "Button 7"
        }
    }
    var actionKey: String { prefKey("mouse", "button\(rawValue)") }
    var shortcutKey: String { prefKey("mouse", "button\(rawValue)Shortcut") }

    /// Earlier versions had a single "side buttons" switch; honor it when no explicit choice was saved.
    var defaultAction: MouseButtonAction {
        let legacy = UserDefaults.standard.object(forKey: prefKey("mouse", "sideButtons")) as? Bool ?? true
        switch self {
        case .back: return legacy ? .back : .passThrough
        case .forward: return legacy ? .forward : .passThrough
        default: return .passThrough
        }
    }

    var action: MouseButtonAction {
        UserDefaults.standard.string(forKey: actionKey).flatMap(MouseButtonAction.init(rawValue:)) ?? defaultAction
    }
}

@MainActor
enum MouseActionRunner {
    /// Stamped on events we post so our own taps let them through.
    nonisolated static let marker: Int64 = 0x42_4E_4D_53 // "BNMS"

    static func perform(_ action: MouseButtonAction, slot: MouseButtonSlot) {
        switch action {
        case .passThrough: return
        case .back: key(kVK_ANSI_LeftBracket, .maskCommand)
        case .forward: key(kVK_ANSI_RightBracket, .maskCommand)
        case .missionControl: missionControl(nil)
        case .appWindows: missionControl("2")
        case .showDesktop: missionControl("1")
        case .spaceLeft: key(kVK_LeftArrow, [.maskControl, .maskSecondaryFn, .maskNumericPad])
        case .spaceRight: key(kVK_RightArrow, [.maskControl, .maskSecondaryFn, .maskNumericPad])
        case .playPause: mediaKey(16) // NX_KEYTYPE_PLAY
        case .copy: key(kVK_ANSI_C, .maskCommand)
        case .paste: key(kVK_ANSI_V, .maskCommand)
        case .newTab: key(kVK_ANSI_T, .maskCommand)
        case .closeTab: key(kVK_ANSI_W, .maskCommand)
        case .custom:
            guard let s = Shortcut.load(slot.shortcutKey, default: nil) else { return }
            key(Int(s.keyCode), cgFlags(s.flags))
        }
    }

    static func cgFlags(_ m: NSEvent.ModifierFlags) -> CGEventFlags {
        var f: CGEventFlags = []
        if m.contains(.command) { f.insert(.maskCommand) }
        if m.contains(.option) { f.insert(.maskAlternate) }
        if m.contains(.control) { f.insert(.maskControl) }
        if m.contains(.shift) { f.insert(.maskShift) }
        return f
    }

    static func key(_ code: Int, _ flags: CGEventFlags) {
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: down) else { continue }
            e.flags = flags
            e.setIntegerValueField(.eventSourceUserData, value: marker)
            e.post(tap: .cgSessionEventTap)
        }
    }

    /// Mission Control's own binary: no argument = Mission Control, "1" = desktop, "2" = app windows.
    /// Works regardless of the user's keyboard shortcut settings.
    private static func missionControl(_ arg: String?) {
        let path = "/System/Applications/Mission Control.app/Contents/MacOS/Mission Control"
        DispatchQueue.global(qos: .userInitiated).async {
            guard FileManager.default.isExecutableFile(atPath: path) else { return }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = arg.map { [$0] } ?? []
            try? p.run()
        }
    }

    private static func mediaKey(_ type: Int) {
        for down in [true, false] {
            let flags = NSEvent.ModifierFlags(rawValue: down ? 0xA00 : 0xB00)
            let data1 = (type << 16) | ((down ? 0xA : 0xB) << 8)
            guard let ev = NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: flags,
                                              timestamp: 0, windowNumber: 0, context: nil, subtype: 8,
                                              data1: data1, data2: -1),
                  let cg = ev.cgEvent else { continue }
            cg.setIntegerValueField(.eventSourceUserData, value: marker)
            cg.post(tap: .cghidEventTap)
        }
    }
}
