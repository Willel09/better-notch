import AppKit
import SwiftUI

struct ScratchNote: Identifiable {
    let id: UUID
    var title: String
    var body: String
}

/// Tab list is stored in UserDefaults; each note body is one .md file on disk.
enum ScratchpadStore {
    private static let queue = DispatchQueue(label: "bn.scratchpad.io")

    static let directory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("BetterNotch/notes", isDirectory: true)
    }()

    static func url(_ id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString).md")
    }

    /// Synchronous read. Call from a background thread only.
    static func read(_ id: UUID) -> String {
        (try? String(contentsOf: url(id), encoding: .utf8)) ?? ""
    }

    static func write(_ text: String, _ id: UUID) {
        queue.async {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? text.write(to: url(id), atomically: true, encoding: .utf8)
        }
    }

    static func delete(_ id: UUID) {
        queue.async { try? FileManager.default.removeItem(at: url(id)) }
    }
}

private struct ScratchIndexEntry: Codable {
    let id: UUID
    let title: String
}

@MainActor
final class ScratchpadModule: NotchModule, ObservableObject {
    let id = "scratchpad"
    let title = "Scratchpad"
    let symbol = "note.text"
    let category = ModuleCategory.productivity
    let summary = "Autosaved notes in tabs, right in the notch."
    let hasNotchTab = true
    let preferredHeight: CGFloat = 220

    @Published private(set) var notes: [ScratchNote] = []
    @Published private(set) var selectedID: UUID?
    @Published private(set) var loaded = false

    private static let indexKey = prefKey("scratchpad", "tabs")
    private static let selectedKey = prefKey("scratchpad", "selected")
    private var saveWork: [UUID: DispatchWorkItem] = [:]

    var selectedNote: ScratchNote? { notes.first { $0.id == selectedID } ?? notes.first }

    // MARK: lifecycle

    func start() {
        guard !loaded else { return }
        load()
    }

    func stop() {
        for id in Array(saveWork.keys) { flush(id) }
    }

    private func load() {
        let data = UserDefaults.standard.data(forKey: Self.indexKey)
        let entries = data.flatMap { try? JSONDecoder().decode([ScratchIndexEntry].self, from: $0) } ?? []
        let savedSelection = UserDefaults.standard.string(forKey: Self.selectedKey).flatMap { UUID(uuidString: $0) }

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let loadedNotes = entries.map { ScratchNote(id: $0.id, title: $0.title, body: ScratchpadStore.read($0.id)) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, !self.loaded else { return }
                    self.notes = loadedNotes
                    self.loaded = true
                    if self.notes.isEmpty {
                        self.addNote()
                    } else {
                        let keep = savedSelection.flatMap { s in self.notes.contains { $0.id == s } ? s : nil }
                        self.selectedID = keep ?? self.notes.first?.id
                    }
                    self.persist()
                }
            }
        }
    }

    // MARK: tabs

    func addNote() {
        let note = ScratchNote(id: UUID(), title: nextTitle(), body: "")
        notes.append(note)
        selectedID = note.id
        persist()
    }

    func select(_ id: UUID) {
        selectedID = id
        persist()
    }

    func rename(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let i = notes.firstIndex(where: { $0.id == id }) else { return }
        notes[i].title = trimmed
        persist()
    }

    /// Removes the tab and deletes its file. The view confirms first when the note has text.
    func closeNote(_ id: UUID) {
        saveWork[id]?.cancel()
        saveWork[id] = nil
        ScratchpadStore.delete(id)
        notes.removeAll { $0.id == id }
        if notes.isEmpty {
            addNote()
        } else if selectedID == id {
            selectedID = notes.first?.id
        }
        persist()
    }

    // MARK: text

    func setBody(_ text: String, for id: UUID) {
        guard let i = notes.firstIndex(where: { $0.id == id }), notes[i].body != text else { return }
        notes[i].body = text
        scheduleSave(id)
    }

    private func scheduleSave(_ id: UUID) {
        saveWork[id]?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.flush(id) }
        }
        saveWork[id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    private func flush(_ id: UUID) {
        saveWork[id]?.cancel()
        saveWork[id] = nil
        guard let note = notes.first(where: { $0.id == id }) else { return }
        ScratchpadStore.write(note.body, id)
    }

    // MARK: persistence

    private func nextTitle() -> String {
        let names = Set(notes.map(\.title))
        var n = notes.count + 1
        while names.contains("Note \(n)") { n += 1 }
        return "Note \(n)"
    }

    private func persist() {
        let entries = notes.map { ScratchIndexEntry(id: $0.id, title: $0.title) }
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: Self.indexKey)
        }
        UserDefaults.standard.set(selectedID?.uuidString, forKey: Self.selectedKey)
    }

    // MARK: views

    func notchView() -> AnyView { AnyView(ScratchpadNotchView(module: self)) }

    func quickActions() -> [QuickAction] {
        [
            QuickAction(id: "scratchpad.new", title: "New scratch note", symbol: "note.text.badge.plus",
                        keywords: ["note", "scratch", "write"],
                        perform: { [weak self] in
                            Notch.open(tab: "scratchpad")
                            self?.addNote()
                        }),
        ]
    }
}
