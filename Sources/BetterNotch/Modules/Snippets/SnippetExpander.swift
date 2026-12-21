import AppKit
import Carbon.HIToolbox
import Foundation

/// Watches typing system-wide and expands snippet triggers. The tap is listen-only,
/// so it never swallows a keystroke; it needs Accessibility permission.
@MainActor
final class SnippetExpander {
    /// Stamped on every event we post so the tap ignores our own backspaces and paste.
    static let syntheticTag: Int64 = 0x424E_534E
    private static let bufferLimit = 32

    weak var owner: SnippetsModule?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var retryTimer: Timer?
    private var buffer = ""

    func start() {
        guard retryTimer == nil else { return }
        installTapIfPossible()
        // Permission may be granted after launch, so keep trying until the tap exists.
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.installTapIfPossible() }
        }
        RunLoop.main.add(timer, forMode: .common)
        retryTimer = timer
    }

    func stop() {
        retryTimer?.invalidate()
        retryTimer = nil
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil
        source = nil
        buffer = ""
        SnippetPaster.cancel()
    }

    private func installTapIfPossible() {
        guard tap == nil, Permissions.isGranted(.accessibility) else { return }
        let types: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << CGEventMask($1.rawValue)) }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                           options: .listenOnly, eventsOfInterest: mask,
                                           callback: snippetEventTapCallback,
                                           userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return }
        let runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        // Main run loop, so `handle` always runs on the main actor.
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        tap = port
        source = runLoopSource
    }

    fileprivate func handle(_ type: CGEventType, _ event: CGEvent) {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            // The caret may have moved, so the typed text no longer describes what is before it.
            buffer = ""
            return
        case .keyDown:
            break
        default:
            return
        }

        if event.getIntegerValueField(.eventSourceUserData) == Self.syntheticTag { return }

        let flags = event.flags
        if flags.contains(.maskCommand) || flags.contains(.maskControl) {
            buffer = ""
            return
        }

        switch Int(event.getIntegerValueField(.keyboardEventKeycode)) {
        case kVK_Delete:
            if !buffer.isEmpty { buffer.removeLast() }
            return
        case kVK_Return, kVK_ANSI_KeypadEnter, kVK_Tab, kVK_Escape,
             kVK_LeftArrow, kVK_RightArrow, kVK_DownArrow, kVK_UpArrow:
            buffer = ""
            return
        default:
            break
        }

        let typed = Self.characters(of: event)
        guard !typed.isEmpty else { return }
        buffer += typed
        if buffer.count > Self.bufferLimit {
            buffer.removeFirst(buffer.count - Self.bufferLimit)
        }
        checkTriggers()
    }

    private func checkTriggers() {
        guard let owner, owner.isLoaded, !buffer.isEmpty else { return }
        // Longest matching trigger wins, so ";sig2" beats ";sig" when both exist.
        guard let match = owner.snippets
            .filter({ $0.enabled && !$0.trigger.isEmpty && buffer.hasSuffix($0.trigger) })
            .max(by: { $0.trigger.count < $1.trigger.count }) else { return }

        buffer = ""
        // Keep the tap callback cheap: clipboard reads and rendering happen on the next main-queue turn.
        let template = match.text
        let count = match.trigger.count
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let owner = self.owner, self.tap != nil else { return }
                guard !owner.isFrontmostExcluded() else { return }
                let clipboard = NSPasteboard.general.string(forType: .string) ?? ""
                let rendered = SnippetTemplate.render(template, clipboard: clipboard)
                SnippetPaster.type(rendered.text, cursorTail: rendered.cursorTail, deleting: count)
            }
        }
    }

    private static func characters(of event: CGEvent) -> String {
        var length = 0
        var chars = [UniChar](repeating: 0, count: 8)
        event.keyboardGetUnicodeString(maxStringLength: chars.count, actualStringLength: &length, unicodeString: &chars)
        guard length > 0 else { return "" }
        let text = String(utf16CodeUnits: chars, count: length)
        // Enter, Tab and friends produce control characters; they are not typed text.
        return text.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) } ? text : ""
    }
}

private func snippetEventTapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                                     refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    if let refcon {
        let expander = Unmanaged<SnippetExpander>.fromOpaque(refcon).takeUnretainedValue()
        MainActor.assumeIsolated { expander.handle(type, event) }
    }
    return Unmanaged.passUnretained(event)
}

/// Replaces typed text by pasting: backspaces, then ⌘V, then the clipboard is put back.
/// Every posted batch re-checks that the target app is still frontmost, and `cancel()` aborts pending steps.
@MainActor
enum SnippetPaster {
    private static var generation = 0

    /// Aborts any pending sequence (used by stop()).
    static func cancel() { generation &+= 1 }

    /// Deletes `deleting` characters before the caret, pastes `text`, then moves the caret left `cursorTail` times.
    static func type(_ text: String, cursorTail: Int, deleting: Int) {
        guard Permissions.isGranted(.accessibility) else { return }
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return }
        generation &+= 1
        let token = generation
        func valid() -> Bool {
            token == generation && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
        }
        guard valid() else { return }
        for _ in 0..<max(0, deleting) {
            postKey(CGKeyCode(kVK_Delete))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            MainActor.assumeIsolated {
                guard valid() else { return }
                let pasteboard = NSPasteboard.general
                let previous = snapshot(pasteboard)
                pasteboard.clearContents()
                pasteboard.setString(text, forType: .string)
                // nspasteboard.org convention: clipboard managers skip transient content.
                pasteboard.setData(Data(), forType: .init("org.nspasteboard.TransientType"))
                let written = pasteboard.changeCount
                postKey(CGKeyCode(kVK_ANSI_V), flags: .maskCommand)

                if cursorTail > 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                        MainActor.assumeIsolated {
                            guard valid() else { return }
                            for _ in 0..<cursorTail { postKey(CGKeyCode(kVK_LeftArrow)) }
                        }
                    }
                }
                // Always restore our own clipboard write, even when the sequence was cancelled.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    MainActor.assumeIsolated {
                        if pasteboard.changeCount == written { restore(previous, to: pasteboard) }
                    }
                }
            }
        }
    }

    private static func postKey(_ key: CGKeyCode, flags: CGEventFlags = []) {
        let source = CGEventSource(stateID: .combinedSessionState)
        for isDown in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: isDown) else { continue }
            // Setting flags explicitly also clears any modifier the user is still holding.
            event.flags = flags
            event.setIntegerValueField(.eventSourceUserData, value: SnippetExpander.syntheticTag)
            event.post(tap: .cghidEventTap)
        }
    }

    private static func snapshot(_ pasteboard: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]] {
        (pasteboard.pasteboardItems ?? []).map { item in
            var contents: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) { contents[type] = data }
            }
            return contents
        }
    }

    private static func restore(_ snapshot: [[NSPasteboard.PasteboardType: Data]], to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        guard !snapshot.isEmpty else { return }
        let items = snapshot.map { contents -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in contents { item.setData(data, forType: type) }
            return item
        }
        items.first?.setData(Data(), forType: .init("org.nspasteboard.TransientType"))
        pasteboard.writeObjects(items)
    }
}
