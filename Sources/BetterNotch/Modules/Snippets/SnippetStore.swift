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

/// Reads and writes ~/Library/Application Support/BetterNotch/snippets.json.
enum SnippetStore {
    static let queue = DispatchQueue(label: "app.betternotch.snippets", qos: .utility)

    enum Load {
        case missing
        case loaded([SnippetItem])
        case failed
    }

    static var fileURL: URL? {
        guard let support = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                         appropriateFor: nil, create: true) else { return nil }
        return support.appendingPathComponent("BetterNotch", isDirectory: true)
            .appendingPathComponent("snippets.json")
    }

    static func read() -> Load {
        guard let url = fileURL else { return .failed }
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        guard let data = try? Data(contentsOf: url),
              let items = try? JSONDecoder().decode([SnippetItem].self, from: data) else {
            // Keep the unreadable file aside rather than overwriting the user's data.
            let aside = url.deletingLastPathComponent()
                .appendingPathComponent("snippets-unreadable-\(Int(Date().timeIntervalSince1970)).json")
            try? FileManager.default.moveItem(at: url, to: aside)
            return .failed
        }
        return .loaded(items)
    }

    static func write(_ items: [SnippetItem]) {
        guard let url = fileURL else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(items) else { return }
        try? data.write(to: url, options: .atomic)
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
