import AppKit
import SwiftUI

struct ScratchNote: Identifiable {
    let id: UUID
    var title: String
    var body: String
}

/// Tab list is stored in UserDefaults; each note body is one .md file on disk.
enum ScratchpadStore {
    fileprivate static let queue = DispatchQueue(label: "bn.scratchpad.io", qos: .utility)

    static let directory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("BetterNotch/notes", isDirectory: true)
    }()

    static func url(_ id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString).md")
    }

    /// Synchronous read. Call from a background thread only. A missing file is an empty note.
    /// Bytes that are not UTF-8 are kept in a `.unreadable` copy before being shown lossily,
    /// so the next autosave can never destroy the original.
    static func read(_ id: UUID) -> String {
        let file = url(id)
        guard let data = try? Data(contentsOf: file) else { return "" }
        if let text = String(data: data, encoding: .utf8) { return text }
        let backup = directory.appendingPathComponent("\(id.uuidString).unreadable-\(Int(Date().timeIntervalSince1970)).md")
        try? data.write(to: backup, options: .atomic)
        return String(decoding: data, as: UTF8.self)
    }

    /// Note files on disk, for recovering notes whose tab entry was lost.
    static func savedIDs() -> [UUID] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "md" }
            .compactMap { UUID(uuidString: $0.deletingPathExtension().lastPathComponent) }
    }

    /// Atomic write; returns an error message or nil. Runs on the caller's thread.
    static func writeNow(_ text: String, _ id: UUID) -> String? {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url(id), options: .atomic)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    static func write(_ text: String, _ id: UUID, completion: @escaping @Sendable (String?) -> Void) {
        queue.async { completion(writeNow(text, id)) }
    }

    static func delete(_ id: UUID) {
        queue.async { try? FileManager.default.removeItem(at: url(id)) }
    }

    /// Blocks until queued writes are done (used when the app quits).
    static func drain() { queue.sync {} }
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
    let preferredHeight: CGFloat = 250

    @Published private(set) var notes: [ScratchNote] = []
    @Published private(set) var selectedID: UUID?
    @Published private(set) var loaded = false
    /// Last autosave failure, shown in the footer until a save succeeds.
    @Published private(set) var saveError: String?

    private static let indexKey = prefKey("scratchpad", "tabs")
    private static let selectedKey = prefKey("scratchpad", "selected")
    private var saveWork: [UUID: DispatchWorkItem] = [:]
    private var loading = false
    /// "New note" requested before the notes finished loading; applied once they are in.
    private var pendingNewNote = false
    private var terminateObserver: NSObjectProtocol?

    var selectedNote: ScratchNote? { notes.first { $0.id == selectedID } ?? notes.first }

    // MARK: lifecycle

    func start() {
        if terminateObserver == nil {
            terminateObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.flushAllNow() }
            }
        }
        guard !loaded, !loading else { return }
        load()
    }

    func stop() {
        for id in Array(saveWork.keys) { flush(id) }
        if let terminateObserver { NotificationCenter.default.removeObserver(terminateObserver) }
        terminateObserver = nil
    }

    /// Quit path: writes every pending note synchronously so the last half second of typing is kept.
    private func flushAllNow() {
        let pending = Array(saveWork.keys)
        for id in pending {
            saveWork[id]?.cancel()
            saveWork[id] = nil
            if let note = notes.first(where: { $0.id == id }) { _ = ScratchpadStore.writeNow(note.body, id) }
        }
        ScratchpadStore.drain()
    }

    private func load() {
        loading = true
        let data = UserDefaults.standard.data(forKey: Self.indexKey)
        let entries = data.flatMap { try? JSONDecoder().decode([ScratchIndexEntry].self, from: $0) } ?? []
        let savedSelection = UserDefaults.standard.string(forKey: Self.selectedKey).flatMap { UUID(uuidString: $0) }

        DispatchQueue.global(qos: .utility).async { [weak self] in
            var loadedNotes = entries.map { ScratchNote(id: $0.id, title: $0.title, body: ScratchpadStore.read($0.id)) }
            // Files without a tab (lost or corrupted index) come back as "Recovered" notes instead of vanishing.
            let known = Set(entries.map(\.id))
            for (n, id) in ScratchpadStore.savedIDs().filter({ !known.contains($0) }).enumerated() {
                let body = ScratchpadStore.read(id)
                guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                loadedNotes.append(ScratchNote(id: id, title: n == 0 ? "Recovered" : "Recovered \(n + 1)", body: body))
            }
            let result = loadedNotes
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, !self.loaded else { return }
                    self.notes = result
                    self.loaded = true
                    self.loading = false
                    if self.notes.isEmpty || self.pendingNewNote {
                        self.pendingNewNote = false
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
        // Before loading, writing the index would drop every saved tab.
        guard loaded else { pendingNewNote = true; return }
        let note = ScratchNote(id: UUID(), title: nextTitle(), body: "")
        notes.append(note)
        selectedID = note.id
        persist()
    }

    func select(_ id: UUID) {
        guard loaded else { return }
        selectedID = id
        persist()
    }

    func rename(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard loaded, !trimmed.isEmpty, let i = notes.firstIndex(where: { $0.id == id }) else { return }
        notes[i].title = String(trimmed.prefix(60))
        persist()
    }

    /// Removes the tab and deletes its file. The view confirms first when the note has text.
    func closeNote(_ id: UUID) {
        guard loaded else { return }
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
        guard loaded, let i = notes.firstIndex(where: { $0.id == id }), notes[i].body != text else { return }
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
        ScratchpadStore.write(note.body, id) { [weak self] failure in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if let failure { self.saveError = "Couldn’t save “\(note.title)”: \(failure)" }
                    else if self.saveError != nil { self.saveError = nil }
                }
            }
        }
    }

    // MARK: persistence

    private func nextTitle() -> String {
        let names = Set(notes.map(\.title))
        var n = notes.count + 1
        while names.contains("Note \(n)") { n += 1 }
        return "Note \(n)"
    }

    private func persist() {
        guard loaded else { return }
        let entries = notes.map { ScratchIndexEntry(id: $0.id, title: $0.title) }
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: Self.indexKey)
        }
        UserDefaults.standard.set(selectedID?.uuidString, forKey: Self.selectedKey)
    }

    // MARK: views

    func notchView() -> AnyView { AnyView(ScratchpadNotchView(module: self)) }
    func widgetView() -> AnyView? { AnyView(ScratchpadWidget(module: self)) }

    func quickActions() -> [QuickAction] {
        [
            QuickAction(id: "scratchpad.new", title: "New Scratch Note", symbol: "note.text.badge.plus",
                        keywords: ["note", "scratch", "write"],
                        perform: { [weak self] in
                            self?.addNote()
                            Notch.open(tab: "scratchpad")
                        }),
        ]
    }
}

/// Dashboard card: the current note's first lines; click opens the tab.
private struct ScratchpadWidget: View {
    @ObservedObject var module: ScratchpadModule

    var body: some View {
        Button { Notch.open(tab: module.id) } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    NotchLabel(text: module.selectedNote?.title ?? module.title)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if module.notes.count > 1 {
                        Text("\(module.notes.count)").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.tertiary)
                    }
                }
                let body = module.selectedNote?.body.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                Text(body.isEmpty ? (module.loaded ? "Empty note. Click to write." : "Loading…") : String(body.prefix(300)))
                    .font(.system(size: 11))
                    .foregroundStyle(body.isEmpty ? Theme.tertiary : Theme.secondary)
                    .lineLimit(4)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .notchHelp("Open Scratchpad")
        .accessibilityLabel("Scratchpad, \(module.selectedNote?.title ?? "no note")")
    }
}
