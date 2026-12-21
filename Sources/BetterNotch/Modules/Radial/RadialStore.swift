import AppKit
import SwiftUI

enum RadialItemKind: String, Codable, CaseIterable {
    case app, file, url, action, submenu
}

struct RadialItem: Codable, Identifiable, Equatable {
    var id = UUID()
    var kind: RadialItemKind
    var title: String
    /// app/file: path, url: string, action: QuickAction id.
    var value: String = ""
    var symbol: String = ""
    var children: [RadialItem] = []
}

struct RadialProfile: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    /// nil = default profile.
    var bundleID: String?
    var items: [RadialItem]
}

let radialMaxItems = 8

@MainActor
final class RadialStore: ObservableObject {
    @Published var profiles: [RadialProfile] = [] {
        didSet { save() }
    }
    private(set) var loaded = false

    nonisolated private static var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("BetterNotch", isDirectory: true).appendingPathComponent("radial.json")
    }

    init() {
        if let data = try? Data(contentsOf: Self.fileURL),
           let p = try? JSONDecoder().decode([RadialProfile].self, from: data), !p.isEmpty {
            profiles = p
            loaded = true
        }
        if !profiles.contains(where: { $0.bundleID == nil }) {
            profiles.insert(RadialProfile(name: "Default", bundleID: nil, items: []), at: 0)
        }
    }

    var needsSeed: Bool { !loaded }

    func seedIfNeeded(actions: [QuickAction]) {
        guard !loaded else { return }
        loaded = true
        var items: [RadialItem] = []
        func app(_ bundle: String) {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) {
                items.append(RadialItem(kind: .app, title: url.deletingPathExtension().lastPathComponent, value: url.path))
            }
        }
        app("com.apple.finder")
        if let b = NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://example.com")!) {
            items.append(RadialItem(kind: .app, title: b.deletingPathExtension().lastPathComponent, value: b.path))
        } else { app("com.apple.Safari") }
        app("com.apple.Terminal")
        app("com.apple.Notes")
        for a in actions.prefix(max(0, 6 - items.count + 2)) where items.count < radialMaxItems && items.count < 8 {
            items.append(RadialItem(kind: .action, title: a.title, value: a.id, symbol: a.symbol))
            if items.count >= 7 { break }
        }
        if let i = profiles.firstIndex(where: { $0.bundleID == nil }) { profiles[i].items = items }
    }

    func items(forBundleID bid: String?) -> [RadialItem] {
        if let bid, let p = profiles.first(where: { $0.bundleID == bid }), !p.items.isEmpty { return p.items }
        return profiles.first(where: { $0.bundleID == nil })?.items ?? []
    }

    private var saveTask: Task<Void, Never>?
    private func save() {
        let snapshot = profiles
        saveTask?.cancel()
        saveTask = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 300_000_000)
            if Task.isCancelled { return }
            let url = Self.fileURL
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(snapshot) { try? data.write(to: url, options: .atomic) }
        }
    }
}

/// Resolve the ring at `path` (submenu ids) inside `items`.
func radialResolve(_ items: [RadialItem], path: [UUID]) -> [RadialItem] {
    var cur = items
    for id in path {
        guard let s = cur.first(where: { $0.id == id }) else { return [] }
        cur = s.children
    }
    return cur
}

/// Mutate the ring at `path` in place.
func radialMutate(_ items: inout [RadialItem], path: ArraySlice<UUID>, _ body: (inout [RadialItem]) -> Void) {
    guard let first = path.first else { body(&items); return }
    guard let i = items.firstIndex(where: { $0.id == first }) else { return }
    radialMutate(&items[i].children, path: path.dropFirst(), body)
}
