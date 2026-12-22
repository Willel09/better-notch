import SwiftUI
import AppKit
import ImageIO
import UniformTypeIdentifiers

// MARK: - Tile catalog

private struct DropTile: Identifiable, Equatable {
    let id: String      // airdrop, share, zip, unzip, convert, compress, move.N, copy.N, openwith, trash
    let title: String
    let symbol: String
    var subtitle: String = ""
}

private enum DropPrefs {
    static let moduleID = "dropactions"
    static let orderKey = prefKey(moduleID, "order")
    static let disabledKey = prefKey(moduleID, "disabled")
    static let foldersKey = prefKey(moduleID, "folders")
    static let formatKey = prefKey(moduleID, "imageFormat")

    static let defaultDisabled = "icloud,copy.0,copy.1,copy.2,copy.3,copy.4"

    static func decodeList(_ s: String) -> [String] { s.split(separator: ",").map(String.init) }

    static func folders(_ json: String) -> [String] {
        guard let d = json.data(using: .utf8), let a = try? JSONDecoder().decode([String].self, from: d) else { return [] }
        return Array(a.prefix(5))
    }
    static func encodeFolders(_ a: [String]) -> String {
        (try? String(data: JSONEncoder().encode(Array(a.prefix(5))), encoding: .utf8)) ?? "[]"
    }

    static func baseTiles(folders: [String]) -> [DropTile] {
        var t: [DropTile] = [
            DropTile(id: "icloud", title: "iCloud", symbol: "icloud.and.arrow.up", subtitle: "Save to Drive"),
            DropTile(id: "airdrop", title: "AirDrop", symbol: "square.and.arrow.up", subtitle: "Send nearby"),
            DropTile(id: "open", title: "Open with", symbol: "app.badge", subtitle: "Default app"),
            DropTile(id: "convert", title: "Convert", symbol: "arrow.triangle.2.circlepath.camera", subtitle: "Images only"),
            DropTile(id: "shelf", title: "Shelf", symbol: "tray.and.arrow.down", subtitle: "Hold files"),
            DropTile(id: "share", title: "Share…", symbol: "person.crop.circle.badge.plus", subtitle: "Share menu"),
            DropTile(id: "zip", title: "Zip", symbol: "doc.zipper", subtitle: "Archive"),
            DropTile(id: "unzip", title: "Unzip", symbol: "arrow.up.doc", subtitle: "Extract"),
            DropTile(id: "compress", title: "Compress", symbol: "arrow.down.right.and.arrow.up.left", subtitle: "Smaller images"),
        ]
        for (i, f) in folders.enumerated() {
            let n = URL(fileURLWithPath: f).lastPathComponent
            t.append(DropTile(id: "move.\(i)", title: "Move", symbol: "folder.badge.plus", subtitle: n))
        }
        for (i, f) in folders.enumerated() {
            let n = URL(fileURLWithPath: f).lastPathComponent
            t.append(DropTile(id: "copy.\(i)", title: "Copy", symbol: "doc.on.doc", subtitle: n))
        }
        t.append(DropTile(id: "openwith", title: "Choose app…", symbol: "arrow.up.forward.app", subtitle: "Pick an app"))
        t.append(DropTile(id: "trash", title: "Trash", symbol: "trash", subtitle: "Or eject"))
        return t
    }

    /// All tiles in user order (including disabled ones).
    static func ordered(folders: [String], order: String) -> [DropTile] {
        let base = baseTiles(folders: folders)
        let o = decodeList(order)
        let rank = Dictionary(uniqueKeysWithValues: o.enumerated().map { ($1, $0) })
        return base.enumerated().sorted {
            (rank[$0.element.id] ?? 1000 + $0.offset) < (rank[$1.element.id] ?? 1000 + $1.offset)
        }.map(\.element)
    }
}

// MARK: - Actions engine

private enum DropEngine {
    struct Failure: Error { let message: String }

    static func load(_ providers: [NSItemProvider]) async -> [URL] {
        var urls: [URL] = []
        for p in providers where p.hasItemConformingToTypeIdentifier("public.file-url") {
            let u: URL? = await withCheckedContinuation { c in
                p.loadItem(forTypeIdentifier: "public.file-url", options: nil) { item, _ in
                    if let d = item as? Data { c.resume(returning: URL(dataRepresentation: d, relativeTo: nil)) }
                    else { c.resume(returning: item as? URL) }
                }
            }
            if let u { urls.append(u) }
        }
        return urls
    }

    static func unique(_ url: URL) -> URL {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return url }
        let dir = url.deletingLastPathComponent()
        let ext = url.pathExtension
        let stem = url.deletingPathExtension().lastPathComponent
        var i = 2
        while true {
            let name = ext.isEmpty ? "\(stem) \(i)" : "\(stem) \(i).\(ext)"
            let c = dir.appendingPathComponent(name)
            if !fm.fileExists(atPath: c.path) { return c }
            i += 1
        }
    }

    static func zip(_ urls: [URL]) throws -> String {
        guard let first = urls.first else { throw Failure(message: "Nothing to zip") }
        let fm = FileManager.default
        let parent = first.deletingLastPathComponent()
        if urls.count == 1 {
            let dest = unique(parent.appendingPathComponent(first.deletingPathExtension().lastPathComponent + ".zip"))
            let r = Shell.run("/usr/bin/ditto", ["-c", "-k", "--keepParent", first.path, dest.path])
            guard r.status == 0 else { throw Failure(message: "Zip failed") }
            return dest.lastPathComponent
        }
        let tmp = fm.temporaryDirectory.appendingPathComponent("bn-zip-\(UUID().uuidString)", isDirectory: true)
        let staging = tmp.appendingPathComponent("Archive", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }
        for u in urls { try fm.copyItem(at: u, to: unique(staging.appendingPathComponent(u.lastPathComponent))) }
        let dest = unique(parent.appendingPathComponent("Archive.zip"))
        let r = Shell.run("/usr/bin/ditto", ["-c", "-k", "--keepParent", staging.path, dest.path])
        guard r.status == 0 else { throw Failure(message: "Zip failed") }
        return dest.lastPathComponent
    }

    static func unzip(_ urls: [URL]) throws -> String {
        let zips = urls.filter { $0.pathExtension.lowercased() == "zip" }
        guard !zips.isEmpty else { throw Failure(message: "No zip files") }
        for z in zips {
            let dest = unique(z.deletingLastPathComponent().appendingPathComponent(z.deletingPathExtension().lastPathComponent, isDirectory: true))
            try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
            let r = Shell.run("/usr/bin/ditto", ["-x", "-k", z.path, dest.path])
            guard r.status == 0 else {
                try? FileManager.default.removeItem(at: dest)   // only the empty/partial folder we just created
                throw Failure(message: "Couldn’t unzip \(z.lastPathComponent)")
            }
        }
        return zips.count == 1 ? "Unzipped" : "Unzipped \(zips.count) archives"
    }

    /// Writes a converted copy next to the original (the original is never touched).
    static func writeImage(_ src: URL, type: UTType, ext: String, quality: Double?, suffix: String) -> Bool {
        guard let s = CGImageSourceCreateWithURL(src as CFURL, nil), CGImageSourceGetCount(s) > 0 else { return false }
        if let srcType = CGImageSourceGetType(s) as String?, UTType(srcType) == type, suffix.isEmpty { return false } // already that format
        let dest = unique(src.deletingLastPathComponent().appendingPathComponent(src.deletingPathExtension().lastPathComponent + suffix + "." + ext))
        guard let d = CGImageDestinationCreateWithURL(dest as CFURL, type.identifier as CFString, 1, nil) else { return false }
        var props: [CFString: Any] = [:]
        if let quality { props[kCGImageDestinationLossyCompressionQuality] = quality }
        let info = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any]
        let hasAlpha = (info?[kCGImagePropertyHasAlpha] as? Bool) ?? false
        if type == .jpeg, hasAlpha, let img = CGImageSourceCreateImageAtIndex(s, 0, nil) {
            // JPEG has no transparency: flatten onto white instead of getting a black background.
            guard let ctx = CGContext(data: nil, width: img.width, height: img.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            let rect = CGRect(x: 0, y: 0, width: img.width, height: img.height)
            ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.fill(rect)
            ctx.draw(img, in: rect)
            guard let flat = ctx.makeImage() else { return false }
            CGImageDestinationAddImage(d, flat, props as CFDictionary)
        } else {
            // Copies pixels plus metadata/orientation straight from the source.
            CGImageDestinationAddImageFromSource(d, s, 0, props as CFDictionary)
        }
        if CGImageDestinationFinalize(d) { return true }
        try? FileManager.default.removeItem(at: dest)
        return false
    }

    static func convert(_ urls: [URL], format: String) throws -> String {
        let (type, ext): (UTType, String) = {
            switch format {
            case "jpeg": return (.jpeg, "jpg")
            case "heic": return (.heic, "heic")
            default: return (.png, "png")
            }
        }()
        var ok = 0
        for u in urls where writeImage(u, type: type, ext: ext, quality: 0.9, suffix: "") { ok += 1 }
        guard ok > 0 else { throw Failure(message: "No images converted (already \(ext.uppercased()) or not images)") }
        return "Converted \(ok) to \(ext.uppercased())"
    }

    static func compress(_ urls: [URL]) throws -> String {
        var ok = 0
        for u in urls where writeImage(u, type: .jpeg, ext: "jpg", quality: 0.6, suffix: "-compressed") { ok += 1 }
        guard ok > 0 else { throw Failure(message: "No images compressed") }
        return "Compressed \(ok) image\(ok == 1 ? "" : "s")"
    }

    static func transfer(_ urls: [URL], to folder: String, move: Bool) throws -> String {
        let dir = URL(fileURLWithPath: folder, isDirectory: true)
        guard FileManager.default.fileExists(atPath: folder) else { throw Failure(message: "Folder “\(dir.lastPathComponent)” is missing") }
        var done = 0
        for u in urls {
            // Dropping a file onto the folder it already lives in must not create "name 2".
            if move, u.deletingLastPathComponent().standardizedFileURL == dir.standardizedFileURL { continue }
            let dest = unique(dir.appendingPathComponent(u.lastPathComponent))
            do {
                if move { try FileManager.default.moveItem(at: u, to: dest) }
                else { try FileManager.default.copyItem(at: u, to: dest) }
                done += 1
            } catch {
                throw Failure(message: "\(move ? "Moved" : "Copied") \(done) of \(urls.count); \(u.lastPathComponent): \(error.localizedDescription)")
            }
        }
        guard done > 0 else { return "Already in \(dir.lastPathComponent)" }
        return "\(move ? "Moved" : "Copied") \(done == 1 ? "" : "\(done) ")to \(dir.lastPathComponent)"
    }

    static func isVolumeRoot(_ u: URL) -> Bool {
        let keys: Set<URLResourceKey> = [.isVolumeKey]
        return (try? u.resourceValues(forKeys: keys))?.isVolume ?? false
    }

    static func trashOrEject(_ urls: [URL]) throws -> String {
        var trashed = 0, ejected = 0
        for u in urls {
            if isVolumeRoot(u) {
                try NSWorkspace.shared.unmountAndEjectDevice(at: u)
                ejected += 1
            } else {
                try FileManager.default.trashItem(at: u, resultingItemURL: nil)
                trashed += 1
            }
        }
        if ejected > 0 && trashed == 0 { return "Ejected" }
        if trashed > 0 && ejected == 0 { return "Moved to Trash" }
        return "Trashed \(trashed), ejected \(ejected)"
    }
}

// MARK: - Module

@MainActor
final class DropActionsModule: NotchModule, NotchDropZoneProvider, ObservableObject {
    let id = "dropactions"
    let title = "Drop Actions"
    let symbol = "square.and.arrow.down.on.square.fill"
    let category = ModuleCategory.files
    let summary = "Drop files on the notch to AirDrop, zip, convert, move or trash them."
    let hasNotchTab = false
    let dropZoneOrder = 1

    func stop() { LiveActivityCenter.shared.remove("dropactions.done") }

    func dropZoneView() -> AnyView { AnyView(DropActionsZone()) }
    func settingsView() -> AnyView? { AnyView(DropActionsSettings()) }
}

// MARK: - Zone view

@MainActor
private func dropFlash(_ message: String, ok: Bool = true) {
    LiveActivityCenter.shared.flash(LiveActivity(
        id: "dropactions.done",
        leading: AnyView(Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
            .font(.system(size: 16, weight: .semibold)).foregroundStyle(ok ? Theme.accent : .orange)),
        trailing: AnyView(Text(message).font(.system(size: 10, weight: .medium)).foregroundStyle(.white).lineLimit(2)
            .multilineTextAlignment(.trailing))
    ))
}

@MainActor
private func perform(tile id: String, urls: [URL]) {
    guard !urls.isEmpty else {
        dropFlash("Drop files here (text and links aren’t supported)", ok: false)
        return
    }
    let folders = DropPrefs.folders(UserDefaults.standard.string(forKey: DropPrefs.foldersKey) ?? "[]")
    let format = UserDefaults.standard.string(forKey: DropPrefs.formatKey) ?? "png"

    func finish(_ r: Result<String, Error>) {
        switch r {
        case .success(let m): dropFlash(m)
        case .failure(let e): dropFlash((e as? DropEngine.Failure)?.message ?? e.localizedDescription, ok: false)
        }
    }
    func background(_ work: @escaping @Sendable () throws -> String) {
        DropState.shared.processing.insert(id)
        Task.detached {
            let r = Result { try work() }
            await MainActor.run {
                DropState.shared.processing.remove(id)
                switch r {
                case .success(let m): DropState.shared.showResult(m, ok: true, tile: id)
                case .failure(let e): DropState.shared.showResult((e as? DropEngine.Failure)?.message ?? e.localizedDescription, ok: false, tile: id)
                }
                finish(r)
            }
        }
    }

    switch id {
    case "icloud":
        let drive = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
        guard FileManager.default.fileExists(atPath: drive.path) else { dropFlash("iCloud Drive isn’t available", ok: false); return }
        background { try DropEngine.transfer(urls, to: drive.path, move: false) }
    case "open":
        if let app = NSWorkspace.shared.urlForApplication(toOpen: urls[0]) {
            NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
            dropFlash("Opened with \(app.deletingPathExtension().lastPathComponent)")
        } else { urls.forEach { NSWorkspace.shared.open($0) } }
    case "shelf":
        for u in urls { ShelfStore.shared.addFile(u) }
        dropFlash("\(urls.count == 1 ? "1 file" : "\(urls.count) files") on the shelf")
    case "airdrop":
        if let service = NSSharingService(named: .sendViaAirDrop), service.canPerform(withItems: urls) {
            service.perform(withItems: urls)
            dropFlash("AirDrop opened")
        } else {
            dropFlash("AirDrop isn’t available", ok: false)
        }
    case "share":
        let host = NSApp.windows.first { $0.isVisible && $0.contentView != nil }?.contentView
        if let host {
            NSSharingServicePicker(items: urls).show(relativeTo: NSRect(x: host.bounds.midX, y: host.bounds.midY, width: 1, height: 1), of: host, preferredEdge: .minY)
        } else {
            dropFlash("Couldn’t open the share menu", ok: false)
        }
    case "zip": background { try DropEngine.zip(urls) }
    case "unzip": background { try DropEngine.unzip(urls) }
    case "convert": background { try DropEngine.convert(urls, format: format) }
    case "compress": background { try DropEngine.compress(urls) }
    case "openwith":
        Notch.collapse()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            let panel = NSOpenPanel()
            panel.title = "Open with…"
            panel.directoryURL = URL(fileURLWithPath: "/Applications")
            panel.allowedContentTypes = [.application]
            panel.allowsMultipleSelection = false
            NSApp.activate(ignoringOtherApps: true)
            if panel.runModal() == .OK, let app = panel.url {
                NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
                dropFlash("Opened with \(app.deletingPathExtension().lastPathComponent)")
            }
        }
    case "trash": background { try DropEngine.trashOrEject(urls) }
    default:
        let parts = id.split(separator: ".")
        if parts.count == 2, let i = Int(parts[1]), i < folders.count {
            let move = parts[0] == "move"
            let folder = folders[i]
            background { try DropEngine.transfer(urls, to: folder, move: move) }
        } else {
            dropFlash("That folder action is no longer configured", ok: false)
        }
    }
}

@MainActor
private final class DropState: ObservableObject {
    static let shared = DropState()
    @Published var processing: Set<String> = []
    @Published var result: (tile: String, message: String, ok: Bool)?
    func showResult(_ m: String, ok: Bool, tile: String) {
        result = (tile, m, ok)
        let token = m
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
            if self?.result?.message == token { self?.result = nil }
        }
    }
}

private struct DropActionsZone: View {
    @AppStorage(DropPrefs.orderKey) private var order = ""
    @AppStorage(DropPrefs.disabledKey) private var disabled = DropPrefs.defaultDisabled
    @AppStorage(DropPrefs.foldersKey) private var foldersJSON = "[]"
    @StateObject private var state = DropState.shared
    @State private var expanded = false
    @State private var dragged: [URL] = []

    private var tiles: [DropTile] {
        let off = Set(DropPrefs.decodeList(disabled))
        return DropPrefs.ordered(folders: DropPrefs.folders(foldersJSON), order: order).filter { !off.contains($0.id) }
    }

    private func refreshDragged() {
        let pb = NSPasteboard(name: .drag)
        dragged = (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }
    private var allImages: Bool {
        !dragged.isEmpty && dragged.allSatisfy { (UTType(filenameExtension: $0.pathExtension)?.conforms(to: .image)) ?? false }
    }
    private var hasZip: Bool { dragged.contains { $0.pathExtension.lowercased() == "zip" } }

    private func applicable(_ id: String) -> Bool {
        if dragged.isEmpty { return true }
        switch id {
        case "convert", "compress": return dragged.contains { (UTType(filenameExtension: $0.pathExtension)?.conforms(to: .image)) ?? false }
        case "unzip": return hasZip
        default: return true
        }
    }

    private func subtitle(_ t: DropTile) -> String {
        if t.id == "open", let u = dragged.first, let app = NSWorkspace.shared.urlForApplication(toOpen: u) {
            return app.deletingPathExtension().lastPathComponent
        }
        if t.id == "convert", !dragged.isEmpty { return allImages ? "To \((UserDefaults.standard.string(forKey: DropPrefs.formatKey) ?? "png").uppercased())" : "Images only" }
        return t.subtitle
    }

    var body: some View {
        let all = tiles
        let primary = Array(all.prefix(5))
        let more = Array(all.dropFirst(5).prefix(14))
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "hand.tap").font(.system(size: 11, weight: .semibold))
                Text("Drop to Action").font(.system(size: 12, weight: .bold))
                Spacer()
                Text("Add actions in Settings → Drop Actions").font(.system(size: 9)).foregroundStyle(Theme.secondary).lineLimit(1)
            }
            .foregroundStyle(.white)
            if all.isEmpty {
                Text("No drop actions enabled. Turn some on in Drop Actions settings.")
                    .font(.system(size: 11)).foregroundStyle(Theme.secondary)
                    .frame(maxWidth: .infinity, minHeight: 58)
            } else if expanded {
                let columns = min(7, max(4, (more.count + 1) / 2))
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: columns), spacing: 4) {
                    ForEach(more) { t in
                        DropTileView(tile: t, subtitle: subtitle(t), dimmed: !applicable(t.id), compact: true, state: state)
                    }
                    ExpandTile(expanded: $expanded, compact: true)
                }
            } else {
                HStack(spacing: 2) {
                    ForEach(primary) { t in
                        DropTileView(tile: t, subtitle: subtitle(t), dimmed: !applicable(t.id), compact: false, state: state)
                    }
                    if !more.isEmpty { ExpandTile(expanded: $expanded, compact: false) }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: 130, alignment: .top)
        .notchStyle()
        .onAppear { refreshDragged(); expanded = false }
        .onChange(of: expanded) { _, _ in refreshDragged() }
    }
}

private struct ExpandTile: View {
    @Binding var expanded: Bool
    let compact: Bool
    @State private var hover = false
    @State private var targeted = false
    @State private var pending: DispatchWorkItem?
    var body: some View {
        DropTileBody(symbol: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                     title: expanded ? "Less" : "Expand", subtitle: expanded ? "Back" : "Hover to show more",
                     compact: compact, highlighted: hover || targeted, dimmed: false, busy: false)
        .contentShape(Rectangle())
        .onHover { h in
            hover = h
            if h && !expanded { withAnimation(.easeOut(duration: 0.15)) { expanded = true } }
        }
        .onTapGesture { withAnimation(.easeOut(duration: 0.15)) { expanded.toggle() } }
        // onHover doesn't fire during a file drag; the drop target state does.
        .onDrop(of: [.fileURL], isTargeted: $targeted) { _ in false }
        .onChange(of: targeted) { _, on in
            pending?.cancel()
            guard on, !expanded else { return }
            let w = DispatchWorkItem { withAnimation(.easeOut(duration: 0.15)) { expanded = true } }
            pending = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: w)
        }
    }
}

private struct DropTileBody: View {
    let symbol: String, title: String, subtitle: String
    let compact: Bool, highlighted: Bool, dimmed: Bool, busy: Bool
    var body: some View {
        VStack(spacing: compact ? 1 : 3) {
            Group {
                if busy { ProgressView().controlSize(.small).tint(.white) }
                else { Image(systemName: symbol).font(.system(size: compact ? 17 : 26, weight: .regular)) }
            }
            .frame(height: compact ? 20 : 30)
            Text(busy ? "Processing…" : title).font(.system(size: compact ? 10 : 12, weight: .bold)).lineLimit(1)
            Text(busy ? "Your file is being handled" : subtitle).font(.system(size: compact ? 8 : 9))
                .foregroundStyle(Theme.secondary).lineLimit(1).truncationMode(.tail)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 4)
        .frame(maxWidth: .infinity)
        .frame(height: compact ? 46 : 74)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(highlighted ? Color.white.opacity(0.12) : .clear))
        .opacity(dimmed ? 0.35 : 1)
        .scaleEffect(highlighted ? 1.03 : 1)
        .animation(.easeOut(duration: 0.12), value: highlighted)
    }
}

private struct DropTileView: View {
    let tile: DropTile
    let subtitle: String
    let dimmed: Bool
    let compact: Bool
    @ObservedObject var state: DropState
    @State private var targeted = false
    @State private var hover = false

    var body: some View {
        let busy = state.processing.contains(tile.id)
        let res = state.result?.tile == tile.id ? state.result : nil
        DropTileBody(symbol: res.map { $0.ok ? "checkmark.circle" : "exclamationmark.triangle" } ?? tile.symbol,
                     title: tile.title,
                     subtitle: res?.message ?? subtitle,
                     compact: compact, highlighted: targeted || hover, dimmed: dimmed && !targeted, busy: busy)
        .onHover { hover = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(tile.title), \(subtitle)")
        .onDrop(of: [.fileURL], isTargeted: $targeted) { providers in
            let id = tile.id
            Task {
                let urls = await DropEngine.load(providers)
                await MainActor.run { perform(tile: id, urls: urls) }
            }
            return true
        }
    }
}

// MARK: - Settings

private struct DropActionsSettings: View {
    @AppStorage(DropPrefs.orderKey) private var order = ""
    @AppStorage(DropPrefs.disabledKey) private var disabled = DropPrefs.defaultDisabled
    @AppStorage(DropPrefs.foldersKey) private var foldersJSON = "[]"
    @AppStorage(DropPrefs.formatKey) private var format = "png"

    private var folders: [String] { DropPrefs.folders(foldersJSON) }
    private var tiles: [DropTile] { DropPrefs.ordered(folders: folders, order: order) }

    private func isOn(_ id: String) -> Bool { !DropPrefs.decodeList(disabled).contains(id) }
    private func set(_ id: String, _ on: Bool) {
        var s = DropPrefs.decodeList(disabled).filter { $0 != id }
        if !on { s.append(id) }
        disabled = s.joined(separator: ",")
    }
    private func move(_ id: String, by d: Int) {
        var ids = tiles.map(\.id)
        guard let i = ids.firstIndex(of: id), ids.indices.contains(i + d) else { return }
        ids.swapAt(i, i + d)
        order = ids.joined(separator: ",")
    }
    private func setFolders(_ a: [String]) { foldersJSON = DropPrefs.encodeFolders(a) }

    /// Removing folder `i` shifts later move./copy. indexes down; keep order and enabled state attached to the right folder.
    private func remap(_ list: String, removing i: Int) -> String {
        DropPrefs.decodeList(list).compactMap { id -> String? in
            let p = id.split(separator: ".")
            guard p.count == 2, p[0] == "move" || p[0] == "copy", let k = Int(p[1]) else { return id }
            if k == i { return nil }
            return k > i ? "\(p[0]).\(k - 1)" : id
        }.joined(separator: ",")
    }
    private func removeFolder(at i: Int) {
        var a = folders
        guard a.indices.contains(i) else { return }
        order = remap(order, removing: i)
        disabled = remap(disabled, removing: i)
        a.remove(at: i)
        setFolders(a)
    }

    private func chooseFolder(at index: Int?) {
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
        guard p.runModal() == .OK, let u = p.url else { return }
        var a = folders
        if let index, a.indices.contains(index) { a[index] = u.path } else { a.append(u.path) }
        setFolders(a)
    }

    var body: some View {
        Form {
            Section {
                ForEach(tiles) { t in
                    HStack {
                        Toggle(isOn: Binding(get: { isOn(t.id) }, set: { set(t.id, $0) })) {
                            Label(t.title, systemImage: t.symbol)
                        }
                        Spacer()
                        Button { move(t.id, by: -1) } label: { Image(systemName: "chevron.up") }.buttonStyle(.borderless)
                            .disabled(t.id == tiles.first?.id).notchHelp("Move up").accessibilityLabel("Move \(t.title) up")
                        Button { move(t.id, by: 1) } label: { Image(systemName: "chevron.down") }.buttonStyle(.borderless)
                            .disabled(t.id == tiles.last?.id).notchHelp("Move down").accessibilityLabel("Move \(t.title) down")
                    }
                }
            } header: {
                Text("Actions")
            } footer: {
                Text("Up to 18 actions are shown while dragging. Use the arrows to reorder them.")
            }
            Section {
                ForEach(Array(folders.enumerated()), id: \.offset) { i, f in
                    HStack {
                        Image(systemName: "folder")
                        Text(f).lineLimit(1).truncationMode(.middle).notchHelp(f)
                        Spacer()
                        Button("Change") { chooseFolder(at: i) }
                        Button(role: .destructive) { removeFolder(at: i) } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless).notchHelp("Remove folder").accessibilityLabel("Remove folder \(f)")
                    }
                }
                if folders.count < 5 { Button("Add folder…") { chooseFolder(at: nil) } }
            } header: {
                Text("Folders (up to 5)")
            } footer: {
                Text("Each folder adds a Move and a Copy tile. Copy tiles start switched off; enable them in the list above. Move only happens when you drop onto a Move tile.")
            }
            Section {
                Picker("Format", selection: $format) {
                    Text("PNG").tag("png")
                    Text("JPEG").tag("jpeg")
                    Text("HEIC").tag("heic")
                }
                .pickerStyle(.segmented)
            } header: {
                Text("Convert image")
            } footer: {
                Text("Converted and compressed images are saved next to the originals. Originals are never changed. Trash moves files to the Trash (recoverable); mounted volumes are ejected.")
            }
        }
        .formStyle(.grouped)
    }
}
