import SwiftUI
import AppKit

// MARK: - Model

struct ShelfDownloadEntry: Identifiable, Equatable, Sendable {
    enum State: Sendable { case inProgress, done }
    let id: String          // full path of the file that is currently on disk
    let name: String        // final file name (temporary suffix removed)
    let url: URL
    let bytes: Int64
    let state: State
    let date: Date
}

struct ShelfDownloadsSnapshot: Sendable {
    var active: [ShelfDownloadEntry] = []
    var finished: [ShelfDownloadEntry] = []   // newest first, never includes the baseline
    var accessLost = false
}

// MARK: - Background watcher (event driven, no polling)

/// Watches the Downloads folder with a directory vnode source and a source per in-progress
/// temporary file (for size growth). Scans are coalesced on a utility queue and published to the main actor.
private final class ShelfDownloadsWatcher: @unchecked Sendable {
    private static let tempExtensions: Set<String> = ["crdownload", "download", "part"]   // Chrome/Edge, Safari, Firefox
    private static let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
    private static let maxFileWatches = 12

    private let dir: URL
    private let queue: DispatchQueue
    private let onChange: @Sendable (ShelfDownloadsSnapshot) -> Void
    private var dirSource: DispatchSourceFileSystemObject?
    private var fileWatches: [String: DispatchSourceFileSystemObject] = [:]
    private var pending: DispatchWorkItem?
    private var known: Set<String> = []

    init(dir: URL, fd: Int32, onChange: @escaping @Sendable (ShelfDownloadsSnapshot) -> Void) {
        self.dir = dir
        self.onChange = onChange
        self.queue = DispatchQueue(label: "bn.shelf.downloads", qos: .utility)
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
                                                            eventMask: [.write, .rename, .delete],
                                                            queue: queue)
        src.setEventHandler { [weak self] in self?.scheduleScan() }
        src.setCancelHandler { close(fd) }
        dirSource = src
    }

    /// Resumes the directory source and takes the baseline (existing files are never shown).
    func start() {
        dirSource?.resume()
        queue.async { self.scan(baseline: true) }
    }

    func stop() {
        queue.async { [self] in
            pending?.cancel()
            pending = nil
            for src in fileWatches.values { src.cancel() }
            fileWatches.removeAll()
            dirSource?.cancel()
            dirSource = nil
        }
    }

    private static func finalName(forTemp name: String) -> String? {
        let ns = name as NSString
        guard tempExtensions.contains(ns.pathExtension.lowercased()) else { return nil }
        let base = ns.deletingPathExtension
        return base.isEmpty ? nil : base
    }

    private func scheduleScan() {
        // Continuous writes must not postpone progress updates indefinitely.
        guard dirSource != nil, pending == nil else { return }
        let work = DispatchWorkItem { [weak self] in self?.scan(baseline: false) }
        pending = work
        queue.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private func scan(baseline: Bool) {
        pending = nil
        let urls: [URL]
        do {
            urls = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: Self.keys,
                                                               options: [.skipsHiddenFiles])
        } catch {
            onChange(ShelfDownloadsSnapshot(accessLost: true))
            return
        }

        var active: [ShelfDownloadEntry] = []
        var settled: [ShelfDownloadEntry] = []
        var tempPaths = Set<String>()
        for url in urls {
            let name = url.lastPathComponent
            let values = try? url.resourceValues(forKeys: Set(Self.keys))
            let size = Int64(values?.fileSize ?? 0)
            let date = values?.contentModificationDate ?? Date()
            if let final = Self.finalName(forTemp: name) {
                tempPaths.insert(url.path)
                active.append(ShelfDownloadEntry(id: url.path, name: final, url: url, bytes: size,
                                                 state: .inProgress, date: date))
            } else {
                settled.append(ShelfDownloadEntry(id: url.path, name: name, url: url, bytes: size,
                                                  state: .done, date: date))
            }
        }

        // A settled name not seen in the previous scan is a newly completed download.
        let newlyDone = settled.filter { !known.contains($0.name) }
        known = Set(settled.map(\.name))

        for path in tempPaths { watchFile(path) }
        for path in fileWatches.keys where !tempPaths.contains(path) {
            fileWatches[path]?.cancel()
            fileWatches[path] = nil
        }

        onChange(ShelfDownloadsSnapshot(
            active: active.sorted { $0.date > $1.date },
            finished: baseline ? [] : newlyDone.sorted { $0.date > $1.date },
            accessLost: false))
    }

    /// Size growth does not touch the directory, so each in-progress file gets its own vnode source.
    private func watchFile(_ path: String) {
        guard fileWatches[path] == nil, fileWatches.count < Self.maxFileWatches else { return }
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
                                                            eventMask: [.extend, .write, .delete, .rename],
                                                            queue: queue)
        src.setEventHandler { [weak self] in self?.scheduleScan() }
        src.setCancelHandler { close(fd) }
        src.resume()
        fileWatches[path] = src
    }
}

// MARK: - Store

/// Opt-in Downloads feature inside the Shelf. Off by default. Never prompts on launch;
/// the Downloads folder is only touched after an explicit user action (toggle or "Allow").
@MainActor
final class ShelfDownloads: ObservableObject {
    static let shared = ShelfDownloads()
    static let prefEnabledKey = prefKey("shelf", "showDownloads")
    private static let accessKey = prefKey("shelf", "downloadsAccessGranted")
    private static let recentLimit = 12
    private static let activeID = "shelf.downloads"
    private static let doneID = "shelf.download-done"

    @Published private(set) var active: [ShelfDownloadEntry] = []
    @Published private(set) var recent: [ShelfDownloadEntry] = []
    @Published private(set) var needsAccess = false

    private var watcher: ShelfDownloadsWatcher?
    private var generation = 0

    private init() {}

    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: prefEnabledKey) }

    /// Called from ShelfModule.start(). Connects silently only if access was granted before.
    func start() {
        guard Self.isEnabled else { return }
        connect(prompt: false)
    }

    /// Called from ShelfModule.stop(). Tears everything down and clears the lists.
    func stop() { disconnect() }

    /// Settings toggle changed (explicit user action).
    func preferenceChanged(_ on: Bool) {
        if on { connect(prompt: true) } else { disconnect() }
    }

    /// Explicit "Allow" button in the Shelf tab or Settings.
    func requestAccess() { connect(prompt: true) }

    func dismiss(_ entry: ShelfDownloadEntry) {
        recent.removeAll { $0.id == entry.id }
    }

    static func openFile(_ url: URL) { NSWorkspace.shared.open(url) }

    static func reveal(_ url: URL) { NSWorkspace.shared.activateFileViewerSelecting([url]) }

    static func openPrivacySettings() {
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders") {
            NSWorkspace.shared.open(u)
        }
    }

    private func connect(prompt: Bool) {
        guard watcher == nil else { return }
        let defaults = UserDefaults.standard
        guard let dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first else {
            needsAccess = true
            return
        }
        // No prompt at launch: without an earlier grant we only show the "Allow" state.
        if !prompt && !defaults.bool(forKey: Self.accessKey) {
            needsAccess = true
            return
        }
        let fd = open(dir.path, O_EVTONLY)
        guard fd >= 0 else {
            defaults.set(false, forKey: Self.accessKey)
            needsAccess = true
            return
        }
        defaults.set(true, forKey: Self.accessKey)
        needsAccess = false
        generation += 1
        let gen = generation
        let w = ShelfDownloadsWatcher(dir: dir, fd: fd) { snap in
            Task { @MainActor in ShelfDownloads.shared.apply(snap, generation: gen) }
        }
        watcher = w
        w.start()
    }

    private func disconnect() {
        generation += 1
        watcher?.stop()
        watcher = nil
        active = []
        recent = []
        needsAccess = false
        LiveActivityCenter.shared.remove(Self.doneID)
        syncLiveActivity()
    }

    private func apply(_ snap: ShelfDownloadsSnapshot, generation gen: Int) {
        guard gen == generation, watcher != nil else { return }
        if snap.accessLost {
            UserDefaults.standard.set(false, forKey: Self.accessKey)
            disconnect()
            needsAccess = true
            return
        }
        active = snap.active
        if !snap.finished.isEmpty {
            let incoming = Set(snap.finished.map(\.id))
            recent = Array((snap.finished + recent.filter { !incoming.contains($0.id) }).prefix(Self.recentLimit))
            LiveActivityCenter.shared.flash(
                LiveActivity(id: Self.doneID, priority: 100,
                             leading: AnyView(ShelfDownloadDoneIcon()),
                             trailing: AnyView(ShelfDownloadDoneLabel())),
                seconds: 3)
        }
        syncLiveActivity()
    }

    private func syncLiveActivity() {
        let shown = LiveActivityCenter.shared.activities[Self.activeID] != nil
        if watcher != nil, !active.isEmpty {
            if !shown {
                LiveActivityCenter.shared.set(
                    LiveActivity(id: Self.activeID, priority: 20,
                                 leading: AnyView(ShelfDownloadingIcon()),
                                 trailing: AnyView(ShelfDownloadingLabel())))
            }
        } else if shown {
            LiveActivityCenter.shared.remove(Self.activeID)
        }
    }
}

// MARK: - Live activity views

private struct ShelfDownloadingIcon: View {
    var body: some View {
        Image(systemName: "arrow.down.circle.fill")
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(Theme.accent)
    }
}

private struct ShelfDownloadingLabel: View {
    @ObservedObject var downloads = ShelfDownloads.shared
    var body: some View {
        let count = downloads.active.count
        Text(count == 1 ? (downloads.active.first?.name ?? "Downloading") : "\(count) downloads")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.white)
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: 78, alignment: .leading)
    }
}

private struct ShelfDownloadDoneIcon: View {
    var body: some View {
        Image(systemName: "checkmark.circle.fill")
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(Theme.accent)
    }
}

private struct ShelfDownloadDoneLabel: View {
    var body: some View {
        Text("Downloaded")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.white)
            .lineLimit(1)
    }
}

// MARK: - Shelf tab strip

/// Row shown at the top of the Shelf tab when downloads are enabled.
struct ShelfDownloadsStrip: View {
    @ObservedObject var downloads = ShelfDownloads.shared

    var body: some View {
        Group {
            if downloads.needsAccess {
                HStack(spacing: 8) {
                    Image(systemName: "lock.shield").foregroundStyle(Theme.accent)
                    Text("Allow access to Downloads to see browser downloads")
                        .font(.system(size: 10)).foregroundStyle(Theme.secondary).lineLimit(1)
                    Spacer(minLength: 0)
                    Button("Allow") { downloads.requestAccess() }
                        .buttonStyle(.borderedProminent).controlSize(.small)
                    Button("Settings") { ShelfDownloads.openPrivacySettings() }
                        .controlSize(.small)
                }
            } else if downloads.active.isEmpty && downloads.recent.isEmpty {
                Text("Browser downloads appear here while they run")
                    .font(.system(size: 10)).foregroundStyle(Theme.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(downloads.active + downloads.recent) { entry in
                            ShelfDownloadChip(entry: entry)
                        }
                    }
                    .padding(.vertical, 1)
                }
            }
        }
        .frame(height: 36)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ShelfDownloadChip: View {
    let entry: ShelfDownloadEntry
    @State private var hover = false

    var body: some View {
        HStack(spacing: 6) {
            if entry.state == .inProgress {
                ProgressView().controlSize(.small).frame(width: 14, height: 14)
            } else {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 12)).foregroundStyle(Theme.accent).frame(width: 14)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.name)
                    .font(.system(size: 10, weight: .medium)).lineLimit(1).truncationMode(.middle)
                Text(detail)
                    .font(.system(size: 9)).foregroundStyle(Theme.tertiary).lineLimit(1)
            }
            .frame(width: 110, alignment: .leading)
            if entry.state == .done {
                NotchIconButton(symbol: "tray.and.arrow.down", size: 20, help: "Add to shelf") {
                    ShelfStore.shared.addFile(entry.url)
                }
                NotchIconButton(symbol: "folder", size: 20, help: "Reveal in Finder") {
                    ShelfDownloads.reveal(entry.url)
                }
            }
        }
        .padding(.horizontal, 8)
        .frame(width: 200, height: 34)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(hover ? Theme.cardHover : Theme.card))
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .help(entry.name)
        .onHover { hover = $0 }
        .onTapGesture {
            if entry.state == .done { ShelfDownloads.openFile(entry.url) }
        }
        .contextMenu {
            if entry.state == .done {
                Button("Open") { ShelfDownloads.openFile(entry.url) }
                Button("Reveal in Finder") { ShelfDownloads.reveal(entry.url) }
                Button("Add to Shelf") { ShelfStore.shared.addFile(entry.url) }
                Button("Remove from List") { ShelfDownloads.shared.dismiss(entry) }
            }
        }
    }

    private var detail: String {
        switch entry.state {
        case .inProgress:
            return ByteCountFormatter.string(fromByteCount: entry.bytes, countStyle: .file) + " so far"
        case .done:
            return "Downloaded " + entry.date.formatted(.relative(presentation: .named))
        }
    }
}
