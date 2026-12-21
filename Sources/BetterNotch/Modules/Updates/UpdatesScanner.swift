import AppKit
import Foundation

struct UpdatesEntry: Identifiable {
    enum Source: String {
        case brew = "Homebrew"
        case store = "App Store"
        case sparkle = "Sparkle"
    }

    let source: Source
    let sourceID: String
    let name: String
    let installed: String
    let available: String
    var appURL: URL?
    var bundleID: String?
    var icon: NSImage?

    var id: String { "\(source.rawValue):\(sourceID)" }
    var nameKey: String { UpdatesScanner.nameKey(name) }
    var appKey: String { bundleID?.lowercased() ?? nameKey }
    var releaseKey: String { "\(appKey):\(available)" }
}

enum UpdatesScanner {
    private struct App {
        let url: URL
        let name: String
        let bundleID: String?
        let version: UpdatesVersion
        let feed: URL?

        var names: [String] {
            [name, url.deletingPathExtension().lastPathComponent].map(UpdatesScanner.nameKey)
        }
    }

    private struct BrewOutdated: Decodable {
        struct Cask: Decodable {
            let name: String
            let installed_versions: [String]
            let current_version: String
        }
        let casks: [Cask]
    }

    private struct BrewInfo: Decodable {
        struct Cask: Decodable {
            struct Artifact: Decodable {
                struct Target: Decodable { let target: String? }

                let appName: String?

                init(from decoder: Decoder) throws {
                    let values = try decoder.container(keyedBy: CodingKeys.self)
                    guard var app = try? values.nestedUnkeyedContainer(forKey: .app),
                          let source = try? app.decode(String.self) else {
                        appName = nil
                        return
                    }
                    let target = (try? app.decode(Target.self))?.target ?? source
                    appName = URL(fileURLWithPath: target).deletingPathExtension().lastPathComponent
                }

                private enum CodingKeys: String, CodingKey { case app }
            }

            let token: String
            let full_token: String?
            let name: [String]
            let artifacts: [Artifact]?
        }
        let casks: [Cask]
    }

    private static let brewPaths = ["/opt/homebrew/bin", "/usr/local/bin"]
    private static let brewEnvironment = ["HOMEBREW_NO_AUTO_UPDATE": "1"]

    static func nameKey(_ name: String) -> String {
        String(name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .filter { $0.isLetter || $0.isNumber })
    }

    static func brew(_ arguments: [String]) -> (out: String, status: Int32) {
        guard let path = executable("brew", in: brewPaths) else { return ("", -1) }
        return Shell.run(path, arguments, env: brewEnvironment)
    }

    static func scan() async -> [UpdatesEntry] {
        let apps = installedApps()
        async let sparkle = sparkleUpdates(apps)
        async let store = storeUpdates(apps)
        async let casks = caskUpdates(apps)
        // Keep the cask row and action when sources overlap.
        let candidates = await casks + store + sparkle
        var updates: [UpdatesEntry] = []
        for var entry in candidates {
            if let index = updates.firstIndex(where: { existing in
                existing.appKey == entry.appKey || existing.nameKey == entry.nameKey
            }) {
                updates[index].appURL = updates[index].appURL ?? entry.appURL
                updates[index].bundleID = updates[index].bundleID ?? entry.bundleID
                continue
            }
            if entry.appURL == nil, let id = entry.bundleID {
                entry.appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
            }
            updates.append(entry)
        }
        return updates.map { entry in
            var entry = entry
            if let url = entry.appURL { entry.icon = NSWorkspace.shared.icon(forFile: url.path) }
            return entry
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private static func executable(_ name: String, in directories: [String]) -> String? {
        directories.filter { $0.hasPrefix("/") }
            .map { URL(fileURLWithPath: $0).appendingPathComponent(name).path }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private static func installedApps() -> [App] {
        let roots = [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications"),
                     URL(fileURLWithPath: "/Applications", isDirectory: true)]
        return roots.flatMap { root -> [App] in
            guard let files = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else { return [] }
            var apps: [App] = []
            for case let url as URL in files where url.pathExtension.lowercased() == "app" {
                files.skipDescendants()
                let plist = url.appendingPathComponent("Contents/Info.plist")
                guard let data = try? Data(contentsOf: plist),
                      let info = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
                else { continue }
                let name = (info["CFBundleDisplayName"] as? String) ?? (info["CFBundleName"] as? String)
                apps.append(App(
                    url: url, name: name ?? url.deletingPathExtension().lastPathComponent,
                    bundleID: info["CFBundleIdentifier"] as? String,
                    version: UpdatesVersion(short: info["CFBundleShortVersionString"] as? String,
                                            build: info["CFBundleVersion"] as? String),
                    feed: (info["SUFeedURL"] as? String).flatMap { URL(string: $0) }
                ))
            }
            return apps
        }
    }

    private static func sparkleUpdates(_ apps: [App]) async -> [UpdatesEntry] {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 10
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        return await withTaskGroup(of: UpdatesEntry?.self) { group in
            var pending = apps.lazy.filter { app in
                guard let feed = app.feed, let scheme = feed.scheme?.lowercased() else { return false }
                return (scheme == "https" || scheme == "http") && feed.host != nil
            }.makeIterator()
            func submitNext() {
                guard let app = pending.next(), let feed = app.feed else { return }
                _ = group.addTaskUnlessCancelled {
                    guard let (data, response) = try? await session.data(from: feed),
                          let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                          let new = UpdatesAppcast.latest(in: data),
                          let installed = app.version.display, let available = new.display,
                          new.compare(to: app.version) == .orderedDescending else { return nil }
                    return UpdatesEntry(
                        source: .sparkle, sourceID: app.bundleID ?? app.url.path, name: app.name,
                        installed: installed == available ? app.version.withBuild : installed,
                        available: installed == available ? new.withBuild : available,
                        appURL: app.url, bundleID: app.bundleID
                    )
                }
            }
            for _ in 0..<6 { submitNext() }
            var results: [UpdatesEntry] = []
            for await entry in group {
                if let entry { results.append(entry) }
                submitNext()
            }
            return results
        }
    }

    private static func caskUpdates(_ apps: [App]) async -> [UpdatesEntry] {
        let result = brew(["outdated", "--cask", "--greedy", "--json=v2"])
        guard let outdated = try? JSONDecoder().decode(BrewOutdated.self, from: Data(result.out.utf8)),
              !Task.isCancelled else { return [] }
        let casks = outdated.casks.filter { cask in
            cask.name.range(of: #"^[a-zA-Z0-9][a-zA-Z0-9@+_.\-/]*$"#, options: .regularExpression) != nil
        }
        guard !casks.isEmpty else { return [] }
        let details = brew(["info", "--cask", "--json=v2"] + casks.map(\.name))
        let info = try? JSONDecoder().decode(BrewInfo.self, from: Data(details.out.utf8))
        return casks.map { cask in
            let metadata = info?.casks.first { $0.full_token == cask.name || $0.token == cask.name }
            let tokenName = cask.name.components(separatedBy: "/").last ?? cask.name
            let names = (metadata?.name ?? []) + [tokenName]
            let artifactNames = metadata?.artifacts?.compactMap(\.appName) ?? []
            let keys = Set((names + artifactNames).map(nameKey))
            let app = apps.first { $0.names.contains(where: keys.contains) }
            return UpdatesEntry(
                source: .brew, sourceID: cask.name, name: app?.name ?? names[0],
                installed: cask.installed_versions.joined(separator: ", "), available: cask.current_version,
                appURL: app?.url, bundleID: app?.bundleID
            )
        }
    }

    private static func storeUpdates(_ apps: [App]) async -> [UpdatesEntry] {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        guard let mas = executable("mas", in: brewPaths + path.components(separatedBy: ":")) else { return [] }
        let result = Shell.run(mas, ["outdated"])
        guard result.status == 0 else { return [] }
        let row = #/^\s*([0-9]+)\s+(.+?)\s+\(\s*(.+?)\s+(?:->|→)\s+(.+?)\s*\)\s*$/#
        return result.out.split(whereSeparator: \.isNewline).compactMap { line in
            guard let match = line.wholeMatch(of: row) else { return nil }
            let name = String(match.2)
            let key = nameKey(name)
            let app = apps.first { $0.names.contains(key) }
            return UpdatesEntry(
                source: .store, sourceID: String(match.1), name: name,
                installed: String(match.3), available: String(match.4),
                appURL: app?.url, bundleID: app?.bundleID
            )
        }
    }
}

private struct UpdatesVersion {
    var short: String?
    var build: String?

    var display: String? { short ?? build }

    var withBuild: String {
        if let short, let build, short != build { return "\(short) (\(build))" }
        return display ?? ""
    }

    func compare(to other: Self) -> ComparisonResult {
        if let build, let otherBuild = other.build {
            return Self.compare(build, otherBuild)
        }
        return Self.compare(display ?? "", other.display ?? "")
    }

    private static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let pattern = #/^[vV]?([0-9]+(?:\.[0-9]+)*)([^+]*)/#
        guard let left = lhs.prefixMatch(of: pattern), let right = rhs.prefixMatch(of: pattern) else {
            return lhs.compare(rhs, options: [.numeric, .caseInsensitive])
        }
        let a = left.1.split(separator: ".")
        let b = right.1.split(separator: ".")
        for i in 0..<max(a.count, b.count) {
            let first = i < a.count ? String(a[i]) : "0"
            let second = i < b.count ? String(b[i]) : "0"
            let result = first.compare(second, options: .numeric)
            if result != .orderedSame { return result }
        }
        if left.2.isEmpty != right.2.isEmpty { return left.2.isEmpty ? .orderedDescending : .orderedAscending }
        return left.2.compare(right.2, options: [.numeric, .caseInsensitive])
    }
}

private final class UpdatesAppcast: NSObject, XMLParserDelegate {
    private var elements: [String] = []
    private var text = ""
    private var item: UpdatesVersion?
    private var enclosures: [UpdatesVersion] = []
    private var latest: UpdatesVersion?

    static func latest(in data: Data) -> UpdatesVersion? {
        let delegate = UpdatesAppcast()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldResolveExternalEntities = false
        return parser.parse() ? delegate.latest : nil
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes: [String: String]) {
        elements.append(name)
        text = ""
        if name == "item" {
            item = UpdatesVersion()
            enclosures.removeAll()
        } else if name == "enclosure", elements.dropLast().last == "item" {
            enclosures.append(UpdatesVersion(short: value(attributes["sparkle:shortVersionString"]),
                                             build: value(attributes["sparkle:version"])))
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if elements.last == "sparkle:shortVersionString" || elements.last == "sparkle:version" {
            text += string
        }
    }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        self.parser(parser, foundCharacters: String(decoding: data, as: UTF8.self))
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName qName: String?) {
        let parent = elements.dropLast().last
        elements.removeLast()
        if name == "item", let item {
            for enclosure in enclosures {
                let candidate = UpdatesVersion(short: enclosure.short ?? item.short, build: enclosure.build ?? item.build)
                if candidate.display != nil,
                   latest.map({ candidate.compare(to: $0) == .orderedDescending }) ?? true {
                    latest = candidate
                }
            }
            self.item = nil
        } else if let value = value(text), name == "sparkle:shortVersionString" || name == "sparkle:version" {
            if parent == "item" {
                if name == "sparkle:version" { item?.build = value } else { item?.short = value }
            } else if parent == "enclosure", let index = enclosures.indices.last {
                if name == "sparkle:version" { enclosures[index].build = value } else { enclosures[index].short = value }
            }
        }
        text = ""
    }

    private func value(_ raw: String?) -> String? {
        guard let clean = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !clean.isEmpty else { return nil }
        return clean
    }
}
