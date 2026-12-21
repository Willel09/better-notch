import AppKit
import Carbon.HIToolbox

/// Global keyboard shortcut via Carbon (works without Accessibility).
///   let hk = HotKey(keyCode: UInt32(kVK_Space), modifiers: [.option]) { ... }
/// Keep a strong reference; deinit unregisters.
@MainActor
final class HotKey {
    private static var handlers: [UInt32: () -> Void] = [:]
    private static var nextID: UInt32 = 1
    private static var installed = false

    private var ref: EventHotKeyRef?
    private let hkID: UInt32

    init?(keyCode: UInt32, modifiers: NSEvent.ModifierFlags, handler: @escaping () -> Void) {
        Self.installIfNeeded()
        hkID = Self.nextID
        Self.nextID += 1
        var r: EventHotKeyRef?
        let status = RegisterEventHotKey(keyCode, Self.carbonFlags(modifiers), EventHotKeyID(signature: OSType(0x424E4F54), id: hkID),
                                         GetApplicationEventTarget(), 0, &r)
        guard status == noErr, let r else { return nil }
        ref = r
        Self.handlers[hkID] = handler
    }

    deinit {
        if let ref { UnregisterEventHotKey(ref) }
        let id = hkID
        Task { @MainActor in HotKey.handlers[id] = nil }
    }

    static func carbonFlags(_ m: NSEvent.ModifierFlags) -> UInt32 {
        var f: UInt32 = 0
        if m.contains(.command) { f |= UInt32(cmdKey) }
        if m.contains(.option) { f |= UInt32(optionKey) }
        if m.contains(.control) { f |= UInt32(controlKey) }
        if m.contains(.shift) { f |= UInt32(shiftKey) }
        return f
    }

    private static func installIfNeeded() {
        guard !installed else { return }
        installed = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &id)
            let key = id.id
            DispatchQueue.main.async { MainActor.assumeIsolated { HotKey.handlers[key]?() } }
            return noErr
        }, 1, &spec, nil, nil)
    }
}

/// A persisted shortcut (key code + modifiers) with a recorder view.
struct Shortcut: Codable, Equatable {
    var keyCode: UInt32
    var modifiers: UInt // NSEvent.ModifierFlags.rawValue

    var flags: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: modifiers) }

    var display: String {
        var s = ""
        if flags.contains(.control) { s += "⌃" }
        if flags.contains(.option) { s += "⌥" }
        if flags.contains(.shift) { s += "⇧" }
        if flags.contains(.command) { s += "⌘" }
        return s + Self.keyName(keyCode)
    }

    static func load(_ key: String, default d: Shortcut?) -> Shortcut? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return d }
        return try? JSONDecoder().decode(Shortcut?.self, from: data)
    }
    static func save(_ s: Shortcut?, _ key: String) {
        UserDefaults.standard.set(try? JSONEncoder().encode(s), forKey: key)
    }

    static let functionKeys: [UInt32: String] = [
        UInt32(kVK_F1): "F1", UInt32(kVK_F2): "F2", UInt32(kVK_F3): "F3", UInt32(kVK_F4): "F4", UInt32(kVK_F5): "F5",
        UInt32(kVK_F6): "F6", UInt32(kVK_F7): "F7", UInt32(kVK_F8): "F8", UInt32(kVK_F9): "F9", UInt32(kVK_F10): "F10",
        UInt32(kVK_F11): "F11", UInt32(kVK_F12): "F12", UInt32(kVK_F13): "F13", UInt32(kVK_F14): "F14", UInt32(kVK_F15): "F15",
        UInt32(kVK_F16): "F16", UInt32(kVK_F17): "F17", UInt32(kVK_F18): "F18", UInt32(kVK_F19): "F19", UInt32(kVK_F20): "F20",
    ]

    static func keyName(_ code: UInt32) -> String {
        let special: [UInt32: String] = [UInt32(kVK_Space): "Space", UInt32(kVK_Return): "↩", UInt32(kVK_Escape): "⎋", UInt32(kVK_Tab): "⇥",
                                         UInt32(kVK_LeftArrow): "←", UInt32(kVK_RightArrow): "→", UInt32(kVK_UpArrow): "↑", UInt32(kVK_DownArrow): "↓",
                                         UInt32(kVK_Delete): "⌫", UInt32(kVK_ForwardDelete): "⌦", UInt32(kVK_Home): "↖", UInt32(kVK_End): "↘",
                                         UInt32(kVK_PageUp): "⇞", UInt32(kVK_PageDown): "⇟", UInt32(kVK_ANSI_KeypadEnter): "⌤"]
        if let s = special[code] ?? functionKeys[code] { return s }
        guard let src = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let ptr = TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) else { return "Key \(code)" }
        let data = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue() as Data
        var dead: UInt32 = 0
        var chars = [UniChar](repeating: 0, count: 4)
        var len = 0
        data.withUnsafeBytes { raw in
            guard let layout = raw.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return }
            UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &len, &chars)
        }
        let name = String(utf16CodeUnits: chars, count: len).trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return name.isEmpty ? "Key \(code)" : name
    }
}

import SwiftUI

/// Click, then press a key combo. Stores into UserDefaults under `key` and calls onChange.
/// Needs at least one modifier, except for function keys (F1–F20). Esc cancels.
struct ShortcutRecorder: View {
    let key: String
    var defaultShortcut: Shortcut? = nil
    var onChange: (Shortcut?) -> Void = { _ in }
    @State private var recording = false
    @State private var current: Shortcut?
    @State private var monitor: Any?
    @State private var hint: String?

    var body: some View {
        HStack(spacing: 4) {
            Button(recording ? (hint ?? "Press keys…") : (current?.display ?? "Record shortcut")) { recording ? stop() : start() }
                .accessibilityLabel(recording ? "Recording shortcut. Press a key combination or Escape to cancel." : "Shortcut: \(current?.display ?? "none"). Click to record.")
            if current != nil {
                Button { set(nil) } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless)
                    .help("Clear shortcut")
                    .accessibilityLabel("Clear shortcut")
            }
        }
        .onAppear { current = Shortcut.load(key, default: defaultShortcut) }
        .onDisappear { if recording { stop() } }
    }

    private func start() {
        if let m = monitor { NSEvent.removeMonitor(m) }
        recording = true
        hint = nil
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            let mods = e.modifierFlags.intersection([.command, .option, .control, .shift])
            if e.keyCode == UInt16(kVK_Escape) { stop(); return nil }
            let isFunctionKey = Shortcut.functionKeys[UInt32(e.keyCode)] != nil
            guard !mods.isEmpty || isFunctionKey else { hint = "Add ⌘, ⌥, ⌃ or ⇧"; return nil }
            set(Shortcut(keyCode: UInt32(e.keyCode), modifiers: mods.rawValue))
            stop()
            return nil
        }
    }
    private func stop() { recording = false; hint = nil; if let m = monitor { NSEvent.removeMonitor(m) }; monitor = nil }
    private func set(_ s: Shortcut?) { current = s; Shortcut.save(s, key); onChange(s) }
}
