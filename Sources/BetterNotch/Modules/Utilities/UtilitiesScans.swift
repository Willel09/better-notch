import Darwin
import Foundation

struct UtilitiesPort: Hashable, Identifiable, Sendable {
    let process: String
    let pid: pid_t
    let port: UInt16
    let started: UInt64?
    var id: String { "\(pid):\(port)" }

    static func startTime(_ pid: pid_t) -> UInt64? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
    }
}

struct UtilitiesFile: Identifiable, Sendable {
    let url: URL
    let name: String
    let bytes: Int64
    var id: URL { url }
}

enum UtilitiesScans {
    private static let fm = FileManager.default
    private static let home = fm.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
    private static let library = home.appendingPathComponent("Library")
    private static let leftoverFolders = [
        "Application Support", "Caches", "Preferences", "Containers", "Group Containers",
        "Logs", "Saved Application State", "HTTPStorages", "WebKit", "LaunchAgents"
    ]
    private static let sizeKeys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey]

    static func ports() -> (rows: [UtilitiesPort], error: String?) {
        let result = Shell.run("/usr/sbin/lsof", ["-nP", "-iTCP", "-sTCP:LISTEN", "-Fpcn"])
        var pid: pid_t = 0
        var process = ""
        var started: UInt64?
        var rows: [String: UtilitiesPort] = [:]
        for field in result.out.split(whereSeparator: \.isNewline) {
            let value = field.dropFirst()
            switch field.first {
            case "p":
                pid = pid_t(value) ?? 0
                started = pid > 1 ? UtilitiesPort.startTime(pid) : nil
                process = ""
            case "c":
                process = String(value)
            case "n":
                guard pid > 0, !process.isEmpty, let suffix = value.split(separator: ":").last,
                      let port = UInt16(suffix) else { continue }
                let row = UtilitiesPort(process: process, pid: pid, port: port, started: started)
                rows[row.id] = row
            default:
                break
            }
        }
        let error = result.status < 0 || result.status > 1 ? "Could not read TCP listeners." : nil
        return (rows.values.sorted { ($0.port, $0.pid) < ($1.port, $1.pid) }, error)
    }

    static func applications() -> [UtilitiesFile] {
        guard let entries = try? fm.contentsOfDirectory(at: URL(fileURLWithPath: "/Applications", isDirectory: true),
                                                       includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { return [] }
        var apps: [URL] = []
        for entry in entries {
            if entry.pathExtension.lowercased() == "app" { apps.append(entry); continue }
            if (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
               let children = try? fm.contentsOfDirectory(at: entry, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                apps.append(contentsOf: children)
            }
        }
        return apps.filter(isRemovableApp).map { file($0, name: appName($0)) }
            .sorted { ($0.bytes, $0.name) > ($1.bytes, $1.name) }
    }

    static func uninstallItems(for url: URL) -> [UtilitiesFile] {
        guard isRemovableApp(url) else { return [] }
        let name = appName(url)
        let names = Set([name, url.deletingPathExtension().lastPathComponent].map { $0.lowercased() })
        let bundleID = Bundle(url: url)?.bundleIdentifier?.lowercased()
        let extensions = [".plist", ".savedstate", ".log", ".binarycookies"]
        var matches: [UtilitiesFile] = [file(url, name: name)]
        for folder in leftoverFolders {
            guard !Task.isCancelled else { break }
            let directory = library.appendingPathComponent(folder)
            guard isDirectDirectory(directory),
                  let entries = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { continue }
            for entry in entries {
                let candidate = entry.lastPathComponent.lowercased()
                let stem = extensions.first(where: { candidate.hasSuffix($0) }).map { String(candidate.dropLast($0.count)) } ?? candidate
                let groupID = candidate.split(separator: ".", maxSplits: 1)
                let hasTeamPrefix = groupID.count == 2 && groupID[0].count == 10 && groupID[0].utf8.allSatisfy {
                    (97...122).contains($0) || (48...57).contains($0)
                }
                let matchesBundle = bundleID.map { id in
                    candidate == id || stem == id || (folder == "Group Containers" && hasTeamPrefix && groupID[1] == id)
                } ?? false
                if matchesBundle || names.contains(candidate) || names.contains(stem) {
                    matches.append(file(entry, name: "\(folder)/\(entry.lastPathComponent)"))
                }
            }
        }
        return matches
    }

    static func cleaner() -> [UtilitiesFile] {
        var directories: [(String, URL)] = [
            ("Application caches", library.appendingPathComponent("Caches")),
            ("Application logs", library.appendingPathComponent("Logs")),
            ("Xcode DerivedData", library.appendingPathComponent("Developer/Xcode/DerivedData")),
            ("npm cache", home.appendingPathComponent(".npm/_cacache"))
        ]
        let searchPath = ProcessInfo.processInfo.environment["PATH"]?.split(separator: ":").map(String.init) ?? []
        let brew = (["/opt/homebrew/bin", "/usr/local/bin"] + searchPath)
            .map { "\($0)/brew" }.first { $0.hasPrefix("/") && fm.isExecutableFile(atPath: $0) }
        if !Task.isCancelled, let brew {
            let result = Shell.run(brew, ["--cache"])
            if result.status == 0, result.out.hasPrefix("/") {
                let url = URL(fileURLWithPath: result.out).standardizedFileURL
                // A custom brew cache may point at unrelated user data; only offer the standard cache tree.
                let cache = library.appendingPathComponent("Caches/Homebrew").path
                if url.path == cache || url.path.hasPrefix(cache + "/") {
                    directories.append(("Homebrew cache", url))
                }
            }
        }
        return directories.map { name, url in
            var bytes: Int64 = 0
            for entry in cleanableContents(url) { bytes += size(entry) }
            return UtilitiesFile(url: url, name: name, bytes: bytes)
        }
    }

    static func cleanableContents(_ url: URL) -> [URL] {
        guard !Task.isCancelled, isDirectDirectory(url) else { return [] }
        let homebrew = library.appendingPathComponent("Caches/Homebrew").path
        let protectHomebrew = url.path == library.appendingPathComponent("Caches").path
        let entries = (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
        return entries.filter { !protectHomebrew || $0.path != homebrew }
    }

    static func isRemovableApp(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        let ownBundle = Bundle.main.bundleURL.resolvingSymlinksInPath().path
        guard url.isFileURL, url.pathExtension.lowercased() == "app",
              path != ownBundle, !path.hasPrefix("/System/"), isDirectDirectory(url) else { return false }
        let volume = try? url.resourceValues(forKeys: [.volumeURLKey, .volumeIsReadOnlyKey])
        guard volume?.volumeIsReadOnly != true else { return false }
        if let root = volume?.volume?.appendingPathComponent("System").path, path.hasPrefix(root + "/") { return false }
        return Bundle(url: url)?.bundleIdentifier != nil
    }

    static func isDirectDirectory(_ url: URL) -> Bool {
        guard url.standardizedFileURL.path == url.resolvingSymlinksInPath().path else { return false }
        return (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }

    static func size(_ url: URL) -> Int64 {
        guard !Task.isCancelled, let root = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              root.isSymbolicLink != true else { return 0 }
        if root.isDirectory != true { return allocatedBytes(url) }
        guard let entries = fm.enumerator(at: url, includingPropertiesForKeys: Array(sizeKeys)) else { return 0 }
        var bytes: Int64 = 0
        for case let file as URL in entries {
            if Task.isCancelled { break }
            bytes += allocatedBytes(file)
        }
        return bytes
    }

    private static func allocatedBytes(_ url: URL) -> Int64 {
        guard let values = try? url.resourceValues(forKeys: sizeKeys), values.isRegularFile == true else { return 0 }
        return Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
    }

    private static func appName(_ url: URL) -> String {
        let bundle = Bundle(url: url)
        return bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? url.deletingPathExtension().lastPathComponent
    }

    private static func file(_ url: URL, name: String) -> UtilitiesFile {
        UtilitiesFile(url: url, name: name, bytes: size(url))
    }
}
