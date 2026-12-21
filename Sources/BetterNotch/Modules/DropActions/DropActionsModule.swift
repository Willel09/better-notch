import SwiftUI
import AppKit
import ImageIO
import UniformTypeIdentifiers

// MARK: - Tile catalog

private struct DropTile: Identifiable, Equatable {
    let id: String      // airdrop, share, zip, unzip, convert, compress, move.N, copy.N, openwith, trash
    let title: String
    let symbol: String
}

private enum DropPrefs {
    static let moduleID = "dropactions"
    static let orderKey = prefKey(moduleID, "order")
    static let disabledKey = prefKey(moduleID, "disabled")
    static let foldersKey = prefKey(moduleID, "folders")
    static let formatKey = prefKey(moduleID, "imageFormat")

    static let defaultDisabled = "copy.0,copy.1,copy.2,copy.3,copy.4"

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
            DropTile(id: "airdrop", title: "AirDrop", symbol: "airplayaudio"),
            DropTile(id: "share", title: "Share…", symbol: "square.and.arrow.up"),
            DropTile(id: "zip", title: "Zip", symbol: "doc.zipper"),
            DropTile(id: "unzip", title: "Unzip", symbol: "arrow.up.doc"),
            DropTile(id: "convert", title: "Convert", symbol: "photo.on.rectangle"),
            DropTile(id: "compress", title: "Compress", symbol: "arrow.down.right.and.arrow.up.left"),
        ]
        for (i, f) in folders.enumerated() {
            let n = URL(fileURLWithPath: f).lastPathComponent
            t.append(DropTile(id: "move.\(i)", title: "Move › \(n)", symbol: "folder.badge.plus"))
        }
        for (i, f) in folders.enumerated() {
            let n = URL(fileURLWithPath: f).lastPathComponent
            t.append(DropTile(id: "copy.\(i)", title: "Copy › \(n)", symbol: "doc.on.doc"))
        }
        t.append(DropTile(id: "openwith", title: "Open with…", symbol: "arrow.up.forward.app"))
        t.append(DropTile(id: "trash", title: "Trash / Eject", symbol: "trash"))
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
        Task.detached {
            let r = Result { try work() }
            await MainActor.run { finish(r) }
        }
    }

    switch id {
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

private struct DropActionsZone: View {
    @AppStorage(DropPrefs.orderKey) private var order = ""
    @AppStorage(DropPrefs.disabledKey) private var disabled = DropPrefs.defaultDisabled
    @AppStorage(DropPrefs.foldersKey) private var foldersJSON = "[]"

    private var tiles: [DropTile] {
        let off = Set(DropPrefs.decodeList(disabled))
        return DropPrefs.ordered(folders: DropPrefs.folders(foldersJSON), order: order).filter { !off.contains($0.id) }
    }

    var body: some View {
        // At most two rows so nothing is clipped: 5…9 columns, 18 tiles max.
        let shown = Array(tiles.prefix(18))
        let columns = min(9, max(5, (shown.count + 1) / 2))
        Group {
            if shown.isEmpty {
                Text("No drop actions enabled. Turn some on in Drop Actions settings.")
                    .font(.system(size: 11)).foregroundStyle(Theme.secondary)
                    .frame(maxWidth: .infinity, minHeight: 58)
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: columns), spacing: 6) {
                    ForEach(shown) { t in DropTileView(tile: t) }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: 130, alignment: .top)
        .notchStyle()
    }
}

private struct DropTileView: View {
    let tile: DropTile
    @State private var targeted = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: tile.symbol).font(.system(size: 17, weight: .semibold))
                .foregroundStyle(targeted ? Theme.accent : .white)
            Text(tile.title).font(.system(size: 9, weight: .medium)).lineLimit(1).truncationMode(.tail)
                .foregroundStyle(targeted ? .white : Theme.secondary)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 58)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tile.title)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(targeted ? Theme.cardHover : Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).stroke(targeted ? Theme.accent : Theme.stroke, lineWidth: targeted ? 1.5 : 0.5))
        .scaleEffect(targeted && !reduceMotion ? 1.04 : 1)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: targeted)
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
                            .disabled(t.id == tiles.first?.id).help("Move up").accessibilityLabel("Move \(t.title) up")
                        Button { move(t.id, by: 1) } label: { Image(systemName: "chevron.down") }.buttonStyle(.borderless)
                            .disabled(t.id == tiles.last?.id).help("Move down").accessibilityLabel("Move \(t.title) down")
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
                        Text(f).lineLimit(1).truncationMode(.middle).help(f)
                        Spacer()
                        Button("Change") { chooseFolder(at: i) }
                        Button(role: .destructive) { removeFolder(at: i) } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless).help("Remove folder").accessibilityLabel("Remove folder \(f)")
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
