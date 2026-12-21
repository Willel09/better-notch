import Foundation

/// One snippet: a short trigger typed in any app that expands into longer text.
struct SnippetItem: Identifiable, Codable, Equatable {
    var id = UUID()
    var trigger: String
    var text: String
    var enabled = true

    /// Seeded the first time the app runs, so the feature is understandable at once.
    static let examples: [SnippetItem] = [
        SnippetItem(trigger: ";date", text: "{date}"),
        SnippetItem(trigger: ";time", text: "{time}"),
        SnippetItem(trigger: ";email-placeholder", text: "name@example.com"),
    ]
}

/// Checks a trigger against the others before saving. Expansion fires on the first matching suffix
/// while typing, so a trigger hidden inside a longer one makes the longer one unreachable.
enum SnippetTriggerCheck {
    /// Same as the expander's typed-text buffer; longer triggers could never match.
    static let maxLength = 32

    /// A blocking problem (save disabled), or nil.
    static func error(_ trigger: String, others: [String]) -> String? {
        let t = trigger.trimmingCharacters(in: .whitespaces)
        if t.isEmpty { return nil }
        if t.count > maxLength { return "Triggers can be at most \(maxLength) characters." }
        if others.contains(t) { return "Another snippet already uses this trigger." }
        return nil
    }

    /// A non-blocking warning about triggers that shadow each other, or nil.
    static func warning(_ trigger: String, others: [String]) -> String? {
        let t = trigger.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return nil }
        if let blocker = others.first(where: { fires($0, before: t) }) {
            return "“\(blocker)” expands while you type this trigger, so this one never fires."
        }
        if let blocked = others.first(where: { fires(t, before: $0) }) {
            return "This trigger expands while you type “\(blocked)”, so that one never fires."
        }
        if t.count == 1 { return "One-character triggers expand every time you type that character." }
        return nil
    }

    /// True when typing `long` would complete `short` before `long` is finished.
    static func fires(_ short: String, before long: String) -> Bool {
        guard !short.isEmpty, short.count < long.count else { return false }
        var prefix = ""
        for character in long.dropLast() {
            prefix.append(character)
            if prefix.hasSuffix(short) { return true }
        }
        return false
    }
}

/// Reads and writes ~/Library/Application Support/BetterNotch/snippets.json.
enum SnippetStore {
    static let queue = DispatchQueue(label: "app.betternotch.snippets", qos: .utility)

    enum Load {
        case missing
        case loaded([SnippetItem])
        /// The file could not be read; `movedTo` is where the unreadable copy was kept.
        case failed(movedTo: String?)
    }

    static var fileURL: URL? {
        guard let support = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                         appropriateFor: nil, create: true) else { return nil }
        return support.appendingPathComponent("BetterNotch", isDirectory: true)
            .appendingPathComponent("snippets.json")
    }

    static func read() -> Load {
        guard let url = fileURL else { return .failed(movedTo: nil) }
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        guard let data = try? Data(contentsOf: url),
              let items = try? JSONDecoder().decode([SnippetItem].self, from: data) else {
            // Keep the unreadable file aside rather than overwriting the user's data.
            let aside = url.deletingLastPathComponent()
                .appendingPathComponent("snippets-unreadable-\(Int(Date().timeIntervalSince1970)).json")
            let moved = (try? FileManager.default.moveItem(at: url, to: aside)) != nil
            return .failed(movedTo: moved ? aside.path : nil)
        }
        return .loaded(items)
    }

    /// Atomic write. Returns an error message for the UI, or nil on success.
    static func write(_ items: [SnippetItem]) -> String? {
        guard let url = fileURL else { return "Application Support folder is unavailable." }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(items).write(to: url, options: .atomic)
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}

/// Resolves {date}, {time}, {clipboard} and {cursor} in snippet text.
enum SnippetTemplate {
    struct Rendered {
        /// Text to paste, with {cursor} removed.
        let text: String
        /// Number of characters after the {cursor} marker, i.e. how far to move left afterwards.
        let cursorTail: Int
    }

    private static let marker = "{cursor}"

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .none
        return f
    }()

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .short
        return f
    }()

    static func render(_ template: String, clipboard: String, now: Date = Date()) -> Rendered {
        let head: String
        var tail: String
        if let range = template.range(of: marker) {
            head = String(template[..<range.lowerBound])
            tail = String(template[range.upperBound...]).replacingOccurrences(of: marker, with: "")
        } else {
            head = template
            tail = ""
        }
        let renderedHead = fill(head, clipboard: clipboard, now: now)
        tail = fill(tail, clipboard: clipboard, now: now)
        return Rendered(text: renderedHead + tail, cursorTail: tail.count)
    }

    private static func fill(_ text: String, clipboard: String, now: Date) -> String {
        text.replacingOccurrences(of: "{date}", with: dateFormatter.string(from: now))
            .replacingOccurrences(of: "{time}", with: timeFormatter.string(from: now))
            // Clipboard last, so its contents are never scanned for variables.
            .replacingOccurrences(of: "{clipboard}", with: clipboard)
    }
}
