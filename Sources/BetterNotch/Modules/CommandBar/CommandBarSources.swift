import AppKit
import ApplicationServices

// MARK: - Files (Spotlight)

/// Spotlight file search by name in the user's home folder. NSMetadataQuery runs asynchronously
/// on the main run loop and reports back through notifications, so it never blocks the UI.
@MainActor
final class CommandBarFileSearch {
    struct Hit: Sendable {
        let url: URL
        let name: String
        let folder: String
    }

    var onResults: ([Hit]) -> Void = { _ in }
    private var query: NSMetadataQuery?
    private var observers: [NSObjectProtocol] = []
    private var pending: DispatchWorkItem?
    private var current = ""

    func search(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != current else { return }
        current = trimmed
        pending?.cancel()
        cancelQuery()
        guard trimmed.count >= 2 else { onResults([]); return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.run(trimmed) }
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: work)
    }

    func stop() {
        pending?.cancel(); pending = nil
        cancelQuery()
        current = ""
    }

    private func cancelQuery() {
        query?.stop()
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers.removeAll()
        query = nil
    }

    private func run(_ text: String) {
        // Spotlight LIKE wildcards are * and ?; strip them from the user's words.
        let words = text.replacingOccurrences(of: "*", with: "").replacingOccurrences(of: "?", with: "")
            .split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return }
        let parts = words.map { NSPredicate(format: "%K LIKE[cd] %@", NSMetadataItemFSNameKey, "*\($0)*") }
        let q = NSMetadataQuery()
        q.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: parts)
        q.searchScopes = [NSMetadataQueryUserHomeScope]
        q.sortDescriptors = [NSSortDescriptor(key: NSMetadataItemLastUsedDateKey as String, ascending: false)]
        let finish: @Sendable (Notification) -> Void = { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let q = note.object as? NSMetadataQuery, self.query === q else { return }
                self.deliver(q)
            }
        }
        observers = [
            NotificationCenter.default.addObserver(forName: .NSMetadataQueryDidFinishGathering, object: q, queue: .main, using: finish),
        ]
        query = q
        if !q.start() { cancelQuery() }
    }

    private func deliver(_ q: NSMetadataQuery) {
        q.disableUpdates()
        var hits: [Hit] = []
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        for i in 0..<min(q.resultCount, 200) {
            guard hits.count < 25, let item = q.result(at: i) as? NSMetadataItem,
                  let path = item.value(forAttribute: NSMetadataItemPathKey) as? String else { continue }
            // Apps are covered by the app source; Library holds caches and internals nobody means.
            if path.hasSuffix(".app") || path.hasPrefix(home + "/Library/") || path.contains("/.") { continue }
            let url = URL(fileURLWithPath: path)
            let folder = url.deletingLastPathComponent().path.replacingOccurrences(of: home, with: "~")
            hits.append(Hit(url: url, name: url.lastPathComponent, folder: folder))
        }
        cancelQuery()
        onResults(hits)
    }
}

// MARK: - Windows

struct CommandBarWindowEntry: Sendable {
    let pid: pid_t
    let appName: String
    let window: SwitcherAXWindow
}

enum CommandBarWindows {
    /// Titled windows of every regular app, through Accessibility (no Screen Recording needed).
    @MainActor
    static func load() async -> [CommandBarWindowEntry] {
        guard AXIsProcessTrusted() else { return [] }
        let own = ProcessInfo.processInfo.processIdentifier
        let apps = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isTerminated && $0.processIdentifier != own
        }
        let names = Dictionary(apps.map { ($0.processIdentifier, $0.localizedName ?? "App") }, uniquingKeysWith: { a, _ in a })
        let pids = apps.map(\.processIdentifier)
        let snapshots = await Task.detached(priority: .userInitiated) { await SwitcherAccessibility.list(pids: pids) }.value
        return pids.flatMap { pid in
            (snapshots[pid] ?? []).filter { !$0.title.isEmpty }.map {
                CommandBarWindowEntry(pid: pid, appName: names[pid] ?? "App", window: $0)
            }
        }
    }

    @MainActor
    static func focus(_ entry: CommandBarWindowEntry) {
        guard let app = NSRunningApplication(processIdentifier: entry.pid) else { return }
        let activated = app.activate(options: [])
        let (pid, title, frame, id) = (entry.pid, entry.window.title, entry.window.frame ?? .null, entry.window.id)
        Task.detached(priority: .userInitiated) {
            SwitcherAccessibility.activate(pid: pid, title: title, frame: frame, id: .accessibility(id), needsActivation: !activated)
        }
    }
}

// MARK: - Menu bar items of the frontmost app

/// AXUIElement is a thread-safe CF type; the box only tells the compiler so.
struct CommandBarAXRef: @unchecked Sendable {
    let element: AXUIElement
}

struct CommandBarMenuEntry: Sendable {
    let title: String
    let path: [String]
    let shortcut: String
    let ref: CommandBarAXRef
}

enum CommandBarMenus {
    private static let limit = 1500

    /// Walks the menu bar of `pid` (skipping the Apple menu). Disabled items and separators are left out.
    static func collect(pid: pid_t) -> [CommandBarMenuEntry] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.4)
        guard let raw = attribute(kAXMenuBarAttribute, of: app), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return [] }
        let bar = unsafeDowncast(raw, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(bar, 0.4)
        let deadline = Date().addingTimeInterval(2.0)
        var out: [CommandBarMenuEntry] = []
        let topItems = (attribute(kAXChildrenAttribute, of: bar) as? [AXUIElement]) ?? []
        for (index, item) in topItems.enumerated() where index > 0 {
            walk(item, path: [], depth: 0, deadline: deadline, into: &out)
            if out.count >= limit || Date() > deadline { break }
        }
        return out
    }

    private static func walk(_ element: AXUIElement, path: [String], depth: Int, deadline: Date, into out: inout [CommandBarMenuEntry]) {
        guard depth < 6, out.count < limit, Date() <= deadline, !Task.isCancelled else { return }
        AXUIElementSetMessagingTimeout(element, 0.3)
        let keys = [kAXRoleAttribute, kAXTitleAttribute, kAXEnabledAttribute, kAXChildrenAttribute,
                    kAXMenuItemCmdCharAttribute, kAXMenuItemCmdModifiersAttribute, kAXMenuItemCmdVirtualKeyAttribute]
        var raw: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, keys as CFArray, [], &raw) == .success,
              let values = raw as? [Any], values.count == keys.count else { return }
        let role = values[0] as? String ?? ""
        let title = (values[1] as? String ?? "").trimmingCharacters(in: .whitespaces)
        let enabled = values[2] as? Bool ?? true
        let children = values[3] as? [AXUIElement] ?? []

        if role == kAXMenuRole as String {
            for child in children { walk(child, path: path, depth: depth + 1, deadline: deadline, into: &out) }
            return
        }
        guard role == kAXMenuItemRole as String || role == kAXMenuBarItemRole as String, !title.isEmpty else { return }
        if !children.isEmpty {
            guard enabled else { return }
            for child in children { walk(child, path: path + [title], depth: depth + 1, deadline: deadline, into: &out) }
            return
        }
        guard role == kAXMenuItemRole as String, enabled else { return }
        let char = values[4] as? String ?? ""
        let mods = values[5] as? Int ?? 0
        let virtualKey = values[6] as? Int
        out.append(CommandBarMenuEntry(title: title, path: path, shortcut: shortcutText(char: char, mods: mods, virtualKey: virtualKey),
                                       ref: CommandBarAXRef(element: element)))
    }

    /// kAXMenuItemCmdModifiers: bit 0 shift, bit 1 option, bit 2 control, bit 3 = no command key.
    private static func shortcutText(char: String, mods: Int, virtualKey: Int?) -> String {
        var key = char.trimmingCharacters(in: .controlCharacters)
        if key.isEmpty, let virtualKey {
            let names: [Int: String] = [36: "↩", 48: "⇥", 49: "Space", 51: "⌫", 53: "⎋", 117: "⌦",
                                        123: "←", 124: "→", 125: "↓", 126: "↑", 122: "F1", 120: "F2", 99: "F3", 118: "F4"]
            key = names[virtualKey] ?? ""
        }
        guard !key.isEmpty else { return "" }
        var s = ""
        if mods & 4 != 0 { s += "⌃" }
        if mods & 2 != 0 { s += "⌥" }
        if mods & 1 != 0 { s += "⇧" }
        if mods & 8 == 0 { s += "⌘" }
        return s + key.uppercased()
    }

    static func press(_ ref: CommandBarAXRef) {
        let element = ref.element
        DispatchQueue.global(qos: .userInitiated).async {
            AXUIElementPerformAction(element, kAXPressAction as CFString)
        }
    }

    private static func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }
}

// MARK: - Emoji

struct CommandBarEmoji: Sendable {
    let glyph: String
    let name: String
}

enum CommandBarEmojiIndex {
    /// Builds the list from the Unicode database that ships with the OS (names come from Unicode.Scalar.Properties).
    static func build() -> [CommandBarEmoji] {
        let ranges: [ClosedRange<UInt32>] = [0x1F300...0x1F5FF, 0x1F600...0x1F64F, 0x1F680...0x1F6FF,
                                             0x1F900...0x1F9FF, 0x1FA70...0x1FAFF, 0x2600...0x27BF,
                                             0x2B00...0x2BFF, 0x2300...0x23FF]
        var out: [CommandBarEmoji] = []
        for range in ranges {
            for value in range {
                guard let scalar = Unicode.Scalar(value) else { continue }
                let p = scalar.properties
                guard p.isEmoji, let name = p.name else { continue }
                if p.isEmojiPresentation {
                    out.append(CommandBarEmoji(glyph: String(scalar), name: name.lowercased()))
                } else if value >= 0x2300 {
                    // Text-default symbols (☀, ✈, ⌛…) need VS16 to render as emoji.
                    out.append(CommandBarEmoji(glyph: String(scalar) + "\u{FE0F}", name: name.lowercased()))
                }
            }
        }
        return out
    }

    static func search(_ query: String, in all: [CommandBarEmoji], limit: Int = 40) -> [CommandBarEmoji] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return Array(all.prefix(limit)) }
        let scored = all.compactMap { e -> (CommandBarEmoji, Int)? in
            let nameWords = e.name.split(separator: " ")
            var score = 0
            for w in words {
                if nameWords.contains(where: { $0 == w }) { score += 3 }
                else if nameWords.contains(where: { $0.hasPrefix(w) }) { score += 2 }
                else if e.name.contains(w) { score += 1 }
                else { return nil }
            }
            return (e, score * 100 - e.name.count)
        }
        return scored.sorted { $0.1 > $1.1 }.prefix(limit).map(\.0)
    }
}
