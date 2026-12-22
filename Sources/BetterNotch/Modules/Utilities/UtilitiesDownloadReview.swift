import AppKit
import Darwin
import SwiftUI

struct UtilitiesDownload: Identifiable, Equatable, Sendable {
    let url: URL
    let bytes: Int64
    let activity: Date
    private let device: Int32
    private let inode: UInt64
    private let changeSeconds: Int
    private let changeNanoseconds: Int
    var id: URL { url }

    private init?(url: URL, cutoff: Date) {
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              let values = try? url.resourceValues(forKeys: [.addedToDirectoryDateKey, .creationDateKey, .contentModificationDateKey]),
              let modified = values.contentModificationDate else { return nil }
        let activity = max(modified, values.creationDate ?? modified, values.addedToDirectoryDate ?? modified)
        guard activity <= cutoff else { return nil }
        self.url = URL(fileURLWithPath: url.path, isDirectory: false)
        self.activity = activity
        bytes = metadata.st_size
        device = metadata.st_dev
        inode = metadata.st_ino
        changeSeconds = metadata.st_ctimespec.tv_sec
        changeNanoseconds = metadata.st_ctimespec.tv_nsec
    }

    private static let forbiddenExtensions: Set<String> = ["download", "crdownload", "part", "partial", "filepart"]

    static func canReview(_ folder: URL) -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let path = folder.path
        return folder.isFileURL && path != "/" && path != home && !home.hasPrefix(path + "/") &&
            path != "/System" && !path.hasPrefix("/System/") && UtilitiesScans.isDirectDirectory(folder)
    }

    static func scan(folders: [URL], olderThan days: Int) -> (downloads: [Self], unavailable: Int) {
        let cutoff = cutoff(days: days)
        var downloads: [URL: Self] = [:]
        var unavailable = 0
        for folder in folders {
            guard !Task.isCancelled else { break }
            guard canReview(folder), let contents = try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.addedToDirectoryDateKey, .creationDateKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else {
                unavailable += 1
                continue
            }
            for url in contents {
                guard !Task.isCancelled else { break }
                guard !forbiddenExtensions.contains(url.pathExtension.lowercased()),
                      let download = Self(url: url, cutoff: cutoff) else { continue }
                downloads[download.url] = download
            }
        }
        return (downloads.values.sorted { ($0.activity, $0.url.path) < ($1.activity, $1.url.path) }, unavailable)
    }

    static func stillMatches(_ downloads: [Self], olderThan days: Int) -> Bool {
        let cutoff = cutoff(days: days)
        let folders = Set(downloads.map { $0.url.deletingLastPathComponent() })
        return folders.allSatisfy(canReview) && downloads.allSatisfy {
            // Enumeration URLs can carry cached resource values; read a fresh URL and identity before Trash.
            Self(url: URL(fileURLWithPath: $0.url.path), cutoff: cutoff) == $0
        }
    }

    var trashItem: UtilitiesFile { UtilitiesFile(url: url, name: url.lastPathComponent, bytes: bytes) }

    private static func cutoff(days: Int) -> Date {
        let now = Date()
        return Calendar.current.date(byAdding: .day, value: -max(1, days), to: now) ?? now
    }
}

@MainActor
final class UtilitiesDownloadPreferences: ObservableObject {
    @AppStorage(prefKey("utilities", "downloads.folders")) private var pathsData = Data()
    @AppStorage(prefKey("utilities", "downloads.ageDays")) var ageDays = 30 {
        didSet {
            objectWillChange.send()
            onChange?()
        }
    }
    @Published private(set) var pickerMessage = ""
    var onChange: (() -> Void)?
    private var panel: NSOpenPanel?

    var folders: [URL] {
        let paths = (try? JSONDecoder().decode([String].self, from: pathsData)) ?? []
        return Array(Set(paths.filter { $0.hasPrefix("/") }.map {
            URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL
        })).sorted { $0.path < $1.path }
    }

    func addFolders() {
        guard panel == nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = true
        panel.prompt = "Add Folders"
        panel.message = "Choose specific folders where your messaging apps save downloads."
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        self.panel = panel
        NSApp.activate()
        panel.begin { [weak self, weak panel] result in
            Task { @MainActor in
                guard let self, let panel, self.panel === panel else { return }
                guard result == .OK else { self.panel = nil; return }
                let selected = panel.urls
                let allowed = await Task.detached(priority: .utility) {
                    selected.map { $0.resolvingSymlinksInPath() }.filter(UtilitiesDownload.canReview)
                }.value
                guard self.panel === panel else { return }
                self.panel = nil
                self.pickerMessage = allowed.count == selected.count ? "" : "Some locations could not be added. Choose specific download folders."
                self.save(Set(self.folders.map(\.path)).union(allowed.map(\.path)).sorted())
            }
        }
    }

    func remove(_ folder: URL) {
        save(folders.filter { $0 != folder }.map(\.path))
    }

    func stop() {
        let current = panel
        panel = nil
        current?.cancel(nil)
    }

    private func save(_ paths: [String]) {
        guard let data = try? JSONEncoder().encode(paths) else { return }
        pathsData = data
        objectWillChange.send()
        onChange?()
    }
}

struct UtilitiesDownloadSettings: View {
    @ObservedObject var preferences: UtilitiesDownloadPreferences

    var body: some View {
        Section("Messaging Downloads") {
            Text("Review only the individual files in folders you add. File contents and message histories are never read.")
                .foregroundStyle(.secondary)
            ForEach(preferences.folders, id: \.self) { folder in
                HStack {
                    Text(folder.path).lineLimit(1).truncationMode(.middle).notchHelp(folder.path)
                    Spacer()
                    Button("Remove Folder") { preferences.remove(folder) }
                        .accessibilityLabel("Remove \(folder.lastPathComponent) from review")
                }
            }
            Button("Add Download Folders…") { preferences.addFolders() }
            if !preferences.pickerMessage.isEmpty {
                Text(preferences.pickerMessage).foregroundStyle(.secondary)
            }
            Stepper("Review files at least \(preferences.ageDays) days old", value: $preferences.ageDays, in: 1...3650)
        }
    }
}
