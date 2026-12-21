import SwiftUI
import AppKit
import UniformTypeIdentifiers
import QuickLookThumbnailing

// MARK: - Model

struct ShelfItem: Identifiable, Codable, Equatable {
    enum Kind: String, Codable { case file, text, link }
    var id = UUID()
    var kind: Kind
    var name: String
    var bookmark: Data?      // files
    var text: String?        // text + link payload
    var added = Date()
}

// MARK: - Store

@MainActor
final class ShelfStore: ObservableObject {
    static let shared = ShelfStore()
    @Published private(set) var items: [ShelfItem] = []
    private var urlCache: [UUID: URL] = [:]
    private let storageQueue = DispatchQueue(label: "bn.shelf.storage", qos: .utility)
    private var editsDuringLoad: [(inout [ShelfItem]) -> Void]?

    nonisolated private static var fileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BetterNotch", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("shelf.json")
    }

    private init() {}

    func load() {
        guard editsDuringLoad == nil else { return }
        editsDuringLoad = []
        storageQueue.async {
            let decoded = (try? Data(contentsOf: Self.fileURL))
                .flatMap { try? JSONDecoder().decode([ShelfItem].self, from: $0) }
            DispatchQueue.main.async {
                var loaded = decoded ?? self.items
                let edits = self.editsDuringLoad ?? []
                self.editsDuringLoad = nil
                for edit in edits { edit(&loaded) }
                self.items = loaded
                if !edits.isEmpty { self.save() }
            }
        }
    }

    private func edit(_ change: @escaping (inout [ShelfItem]) -> Void) {
        if editsDuringLoad != nil {
            editsDuringLoad?.append(change)
            return
        }
        change(&items)
        save()
    }

    private func save() {
        let snapshot = items
        storageQueue.async {
            if let data = try? JSONEncoder().encode(snapshot) { try? data.write(to: Self.fileURL, options: .atomic) }
        }
    }

    func url(for item: ShelfItem) -> URL? {
        guard item.kind == .file, let data = item.bookmark else { return nil }
        if let u = urlCache[item.id] { return u }
        var stale = false
        var resolved: URL?
        if let u = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale) {
            resolved = u
        } else if let u = try? URL(resolvingBookmarkData: data, options: [.withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale) {
            resolved = u
        }
        if let resolved {
            urlCache[item.id] = resolved
            if stale, let fresh = try? resolved.bookmarkData() {
                edit { items in
                    guard let i = items.firstIndex(where: { $0.id == item.id }) else { return }
                    items[i].bookmark = fresh
                    items[i].name = resolved.lastPathComponent
                }
            }
        }
        return resolved
    }

    func addFile(_ url: URL) {
        let data = (try? url.bookmarkData(options: [.withSecurityScope])) ?? (try? url.bookmarkData())
        guard let data else { return }
        let item = ShelfItem(kind: .file, name: url.lastPathComponent, bookmark: data)
        edit { $0.insert(item, at: 0) }
    }

    func addText(_ s: String) {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        let item = ShelfItem(kind: .text, name: String(t.prefix(40)), text: t)
        edit { $0.insert(item, at: 0) }
    }

    func addLink(_ u: URL) {
        let item = ShelfItem(kind: .link, name: u.host ?? u.absoluteString, text: u.absoluteString)
        edit { $0.insert(item, at: 0) }
    }

    func remove(_ item: ShelfItem) {
        urlCache[item.id] = nil
        edit { $0.removeAll { $0.id == item.id } }
    }

    func clear() {
        urlCache.removeAll()
        edit { $0.removeAll() }
    }

    var fileURLs: [URL] { items.compactMap { url(for: $0) } }

    /// Accepts dropped providers (files, links, text). Returns true if something was handled.
    @discardableResult
    func ingest(_ providers: [NSItemProvider]) -> Bool {
        var handled = false
        for p in providers {
            if p.hasItemConformingToTypeIdentifier("public.file-url") {
                handled = true
                p.loadItem(forTypeIdentifier: "public.file-url", options: nil) { item, _ in
                    var url: URL?
                    if let d = item as? Data { url = URL(dataRepresentation: d, relativeTo: nil) }
                    else if let u = item as? URL { url = u }
                    guard let url else { return }
                    DispatchQueue.main.async { MainActor.assumeIsolated { self.addFile(url) } }
                }
            } else if p.hasItemConformingToTypeIdentifier("public.url") {
                handled = true
                p.loadItem(forTypeIdentifier: "public.url", options: nil) { item, _ in
                    var url: URL?
                    if let d = item as? Data { url = URL(dataRepresentation: d, relativeTo: nil) }
                    else if let u = item as? URL { url = u }
                    guard let url else { return }
                    DispatchQueue.main.async { MainActor.assumeIsolated { self.addLink(url) } }
                }
            } else if p.canLoadObject(ofClass: NSString.self) {
                handled = true
                _ = p.loadObject(ofClass: NSString.self) { obj, _ in
                    guard let s = obj as? String else { return }
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            if let u = URL(string: s.trimmingCharacters(in: .whitespacesAndNewlines)), let sc = u.scheme, sc.hasPrefix("http") {
                                self.addLink(u)
                            } else { self.addText(s) }
                        }
                    }
                }
            }
        }
        return handled
    }

    // Actions

    func quickLook(_ item: ShelfItem) {
        guard let u = url(for: item) else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/qlmanage")
            p.arguments = ["-p", u.path]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try? p.run()
        }
    }

    func open(_ item: ShelfItem) {
        switch item.kind {
        case .file: if let u = url(for: item) { NSWorkspace.shared.open(u) }
        case .link: if let s = item.text, let u = URL(string: s) { NSWorkspace.shared.open(u) }
        case .text:
            if let s = item.text { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s, forType: .string) }
        }
    }

    func reveal(_ item: ShelfItem) {
        if let u = url(for: item) { NSWorkspace.shared.activateFileViewerSelecting([u]) }
    }

    func airDropAll() {
        var objs: [Any] = fileURLs
        for i in items where i.kind == .link { if let s = i.text, let u = URL(string: s) { objs.append(u) } }
        for i in items where i.kind == .text { if let s = i.text { objs.append(s) } }
        guard !objs.isEmpty else { return }
        NSSharingService(named: .sendViaAirDrop)?.perform(withItems: objs)
    }

    func provider(for item: ShelfItem) -> NSItemProvider {
        switch item.kind {
        case .file:
            if let u = url(for: item) { return NSItemProvider(contentsOf: u) ?? NSItemProvider(object: u as NSURL) }
            return NSItemProvider()
        case .link:
            if let s = item.text, let u = URL(string: s) { return NSItemProvider(object: u as NSURL) }
            return NSItemProvider()
        case .text:
            return NSItemProvider(object: (item.text ?? "") as NSString)
        }
    }
}

// MARK: - Module

@MainActor
final class ShelfModule: NotchModule, NotchDropZoneProvider, ObservableObject {
    let id = "shelf"
    let title = "Shelf"
    let symbol = "tray.full.fill"
    let category = ModuleCategory.files
    let summary = "Park files in the notch and drag them out later."
    let hasNotchTab = true
    let dropZoneOrder = 0
    var preferredHeight: CGFloat { ShelfDownloads.isEnabled ? 192 : 150 }

    private let store = ShelfStore.shared

    func start() {
        store.load()
        ShelfDownloads.shared.start()
    }

    func stop() { ShelfDownloads.shared.stop() }

    func notchView() -> AnyView { AnyView(ShelfTabView(store: store)) }
    func dropZoneView() -> AnyView { AnyView(ShelfDropZone(store: store)) }

    func widgetView() -> AnyView? { AnyView(ShelfWidget(store: store)) }

    func settingsView() -> AnyView? { AnyView(ShelfSettings(store: store)) }

    func quickActions() -> [QuickAction] {
        [
            QuickAction(id: "shelf.open", title: "Open Shelf", symbol: "tray.full", keywords: ["shelf", "files"]) { Notch.open(tab: "shelf") },
            QuickAction(id: "shelf.clear", title: "Clear Shelf", symbol: "trash", keywords: ["shelf", "empty"]) { ShelfStore.shared.clear() },
            QuickAction(id: "shelf.airdrop", title: "AirDrop Shelf", symbol: "airplayaudio", keywords: ["shelf", "share"]) { ShelfStore.shared.airDropAll() },
        ]
    }
}

// MARK: - Views

private struct ShelfDropZone: View {
    @ObservedObject var store: ShelfStore
    @State private var targeted = false
    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: targeted ? "tray.and.arrow.down.fill" : "tray.full.fill")
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(targeted ? Theme.accent : .white)
                .scaleEffect(targeted ? 1.1 : 1)
                .animation(.spring(response: 0.3, dampingFraction: 0.7), value: targeted)
            Text(targeted ? "Release to park" : "Shelf").font(.system(size: 12, weight: .semibold))
            Text(store.items.isEmpty ? "Files, links or text" : "\(store.items.count) parked")
                .font(.system(size: 10)).foregroundStyle(Theme.secondary)
        }
        .notchStyle()
        .frame(width: 150, height: 130)
        .background(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).fill(targeted ? Theme.cardHover : Theme.card))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous)
            .strokeBorder(targeted ? Theme.accent : Theme.stroke, style: StrokeStyle(lineWidth: targeted ? 1.5 : 0.5, dash: targeted ? [] : [4, 3])))
        .onDrop(of: [.fileURL, .url, .plainText], isTargeted: $targeted) { providers in store.ingest(providers) }
    }
}

private struct ShelfWidget: View {
    @ObservedObject var store: ShelfStore
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Image(systemName: "tray.full.fill").foregroundStyle(Theme.accent)
            Spacer()
            Text("\(store.items.count)").font(.system(size: 26, weight: .semibold, design: .rounded)).monospacedDigit()
            Text(store.items.isEmpty ? "Drop files here" : (store.items.count == 1 ? "item parked" : "items parked"))
                .font(.system(size: 10)).foregroundStyle(Theme.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(10)
        .notchStyle()
    }
}

private struct ShelfTabView: View {
    @ObservedObject var store: ShelfStore
    @AppStorage(ShelfDownloads.prefEnabledKey) var showDownloads = false
    @State private var targeted = false

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                NotchLabel(text: "Shelf")
                if !store.items.isEmpty {
                    Text("\(store.items.count)").font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(Capsule().fill(Theme.card)).foregroundStyle(Theme.secondary)
                }
                Spacer()
                if !store.items.isEmpty {
                    NotchIconButton(symbol: "airplayaudio", size: 22, help: "AirDrop all") { store.airDropAll() }
                    NotchIconButton(symbol: "xmark", size: 22, help: "Clear shelf") { store.clear() }
                }
            }
            if showDownloads {
                ShelfDownloadsStrip()
            }
            if store.items.isEmpty {
                VStack(spacing: 5) {
                    Image(systemName: targeted ? "tray.and.arrow.down.fill" : "tray.and.arrow.down")
                        .font(.system(size: 22)).foregroundStyle(targeted ? Theme.accent : Theme.tertiary)
                    Text("Shelf is empty").font(.system(size: 12, weight: .semibold))
                    Text("Drop files, links or text on the notch, then drag them out anywhere.")
                        .font(.system(size: 11)).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous)
                    .strokeBorder(targeted ? Theme.accent : Theme.stroke, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(store.items) { item in ShelfItemView(store: store, item: item) }
                    }
                    .padding(.vertical, 2)
                }
                .frame(maxHeight: .infinity)
            }
        }
        .padding(.horizontal, 4)
        .notchStyle()
        .background(RoundedRectangle(cornerRadius: Theme.radius).fill(targeted ? Theme.cardHover.opacity(0.5) : .clear))
        .onDrop(of: [.fileURL, .url, .plainText], isTargeted: $targeted) { store.ingest($0) }
    }
}

private struct ShelfItemView: View {
    @ObservedObject var store: ShelfStore
    let item: ShelfItem
    @State private var hover = false
    @State private var thumb: NSImage?

    var body: some View {
        VStack(spacing: 4) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous).fill(hover ? Theme.cardHover : Theme.card)
                content
            }
            .frame(width: 74, height: 74)
            .overlay(alignment: .topTrailing) {
                if hover {
                    Button { store.remove(item) } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 15)).foregroundStyle(.white, Color.black.opacity(0.7))
                    }
                    .buttonStyle(.plain).padding(2)
                }
            }
            Text(item.name).font(.system(size: 10)).lineLimit(1).truncationMode(.middle)
                .foregroundStyle(hover ? .white : Theme.secondary).frame(width: 74)
        }
        .onHover { hover = $0 }
        .onTapGesture(count: 2) { store.open(item) }
        .onDrag { store.provider(for: item) }
        .contextMenu {
            Button(item.kind == .text ? "Copy" : "Open") { store.open(item) }
            if item.kind == .file {
                Button("Quick Look") { store.quickLook(item) }
                Button("Reveal in Finder") { store.reveal(item) }
            }
            Button("Remove") { store.remove(item) }
        }
        .task(id: item.id) { await loadThumb() }
    }

    @ViewBuilder private var content: some View {
        switch item.kind {
        case .file:
            if let thumb { Image(nsImage: thumb).resizable().scaledToFit().padding(5) }
            else if let u = store.url(for: item) { Image(nsImage: NSWorkspace.shared.icon(forFile: u.path)).resizable().scaledToFit().padding(10) }
            else { Image(systemName: "questionmark.folder").font(.system(size: 24)).foregroundStyle(Theme.tertiary) }
        case .link:
            VStack(spacing: 4) {
                Image(systemName: "link").font(.system(size: 20)).foregroundStyle(Theme.accent)
                Text(item.text ?? "").font(.system(size: 8)).lineLimit(2).foregroundStyle(Theme.secondary).padding(.horizontal, 4)
            }
        case .text:
            Text(item.text ?? "").font(.system(size: 9)).lineLimit(5).foregroundStyle(.white.opacity(0.85))
                .padding(6).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func loadThumb() async {
        guard item.kind == .file, let url = await MainActor.run(body: { store.url(for: item) }) else { return }
        let req = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 74, height: 74),
                                               scale: NSScreen.main?.backingScaleFactor ?? 2, representationTypes: .thumbnail)
        if let rep = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: req) {
            await MainActor.run { thumb = rep.nsImage }
        }
    }
}

private struct ShelfSettings: View {
    @ObservedObject var store: ShelfStore
    @ObservedObject var downloads = ShelfDownloads.shared
    @AppStorage(ShelfDownloads.prefEnabledKey) var showDownloads = false

    var body: some View {
        Form {
            Section("Shelf") {
                LabeledContent("Parked items", value: "\(store.items.count)")
                Button("Clear shelf", role: .destructive) { store.clear() }.disabled(store.items.isEmpty)
                Button("AirDrop all") { store.airDropAll() }.disabled(store.items.isEmpty)
            }
            Section("Downloads") {
                Toggle("Show browser downloads", isOn: $showDownloads)
                    .onChange(of: showDownloads) { _, on in ShelfDownloads.shared.preferenceChanged(on) }
                if downloads.needsAccess {
                    Button("Allow access to Downloads") { downloads.requestAccess() }
                    Button("Open Privacy & Security settings") { ShelfDownloads.openPrivacySettings() }
                }
            }
            Section {
                Text("Stored in ~/Library/Application Support/BetterNotch/shelf.json. Files are referenced, not copied.")
                    .font(.footnote).foregroundStyle(.secondary)
                Text("Off by default. When on, the Downloads folder is watched for file events (no polling) and only while this module is enabled. Downloads are listed in memory and cleared when turned off. Nothing is read until you allow access.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
