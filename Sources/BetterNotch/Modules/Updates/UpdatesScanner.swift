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
    struct Report {
        var entries: [UpdatesEntry]
        var notes: [String]
    }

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
            let name: String?
            let token: String?
            let installed: String
            let current_version: String

            private enum CodingKeys: String, CodingKey { case name, token, installed_versions, current_version }

            init(from decoder: Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                name = try values.decodeIfPresent(String.self, forKey: .name)
                token = try values.decodeIfPresent(String.self, forKey: .token)
                current_version = try values.decode(String.self, forKey: .current_version)
                installed = (try? values.decode([String].self, forKey: .installed_versions).joined(separator: ", "))
                    ?? (try? values.decode(String.self, forKey: .installed_versions)) ?? "Unknown"
            }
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

    static func nameKey(_ name: String) -> String {
        String(name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .filter { $0.isLetter || $0.isNumber })
    }

    static func scan() async -> Report {
        let apps = installedApps()
        async let sparkle = sparkleUpdates(apps)
        async let store = storeUpdates(apps)
        async let casks = caskUpdates(apps)
        // Keep the cask row and action when sources overlap.
        let sources = await [casks, store, sparkle]
        let candidates = sources.flatMap(\.entries)
        var updates: [UpdatesEntry] = []
        for var entry in candidates {
            if let index = updates.firstIndex(where: { existing in
                if existing.id == entry.id { return true }
                if let a = existing.bundleID, let b = entry.bundleID { return a.caseInsensitiveCompare(b) == .orderedSame }
                return existing.source != entry.source && !existing.nameKey.isEmpty && existing.nameKey == entry.nameKey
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
        let rows = updates.map { entry in
            var entry = entry
            if let url = entry.appURL { entry.icon = NSWorkspace.shared.icon(forFile: url.path) }
            return entry
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return Report(entries: rows, notes: sources.flatMap(\.notes))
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
                if Task.isCancelled { break }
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

    private static func sparkleUpdates(_ apps: [App]) async -> Report {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 10
        let session = URLSession(configuration: config, delegate: UpdatesHTTPSRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let feedApps = apps.filter { $0.feed != nil }
        let secureApps = feedApps.filter { $0.feed.map(UpdatesHTTPSRedirects.isHTTPS) ?? false }
        return await withTaskGroup(of: (UpdatesEntry?, Bool).self) { group in
            var pending = secureApps.makeIterator()
            func submitNext() {
                guard let app = pending.next(), let feed = app.feed else { return }
                _ = group.addTaskUnlessCancelled {
                    guard let data = try? await feedData(session, feed) else { return (nil, false) }
                    guard let feed = UpdatesAppcast.parse(data) else { return (nil, false) }
                    guard let new = feed.latest, let installed = app.version.display, let available = new.display,
                          new.compare(to: app.version) == .orderedDescending else { return (nil, true) }
                    return (UpdatesEntry(
                        source: .sparkle, sourceID: app.bundleID ?? app.url.path, name: app.name,
                        installed: installed == available ? app.version.withBuild : installed,
                        available: installed == available ? new.withBuild : available,
                        appURL: app.url, bundleID: app.bundleID
                    ), true)
                }
            }
            for _ in 0..<6 { submitNext() }
            var results: [UpdatesEntry] = []
            var failures = feedApps.count - secureApps.count
            for await (entry, succeeded) in group {
                if let entry { results.append(entry) }
                if !succeeded { failures += 1 }
                submitNext()
            }
            return Report(entries: results, notes: failures == 0 ? [] : ["\(failures) Sparkle feeds could not be checked over HTTPS."])
        }
    }

    private static func feedData(_ session: URLSession, _ url: URL) async throws -> Data {
        let (bytes, response) = try await session.bytes(from: url)
        let limit = 2 << 20
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              response.url.map(UpdatesHTTPSRedirects.isHTTPS) == true, response.expectedContentLength <= limit else {
            throw URLError(.badServerResponse)
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return data
    }

    private static func caskUpdates(_ apps: [App]) async -> Report {
        guard BrewCLI.path != nil else { return Report(entries: [], notes: []) }
        let result = await BrewRunner.read(args: ["outdated", "--cask", "--greedy", "--json=v2"])
        guard !Task.isCancelled else { return Report(entries: [], notes: []) }
        guard result.status == 0, let outdated = try? JSONDecoder().decode(BrewOutdated.self, from: Data(result.text.utf8)) else {
            return Report(entries: [], notes: ["Homebrew couldn’t check for cask updates."])
        }
        let casks = outdated.casks.compactMap { cask -> (BrewOutdated.Cask, String)? in
            guard let name = cask.token ?? cask.name, BrewParse.isPackageName(name) else { return nil }
            return (cask, name)
        }
        guard !casks.isEmpty else { return Report(entries: [], notes: []) }
        let details = await BrewRunner.read(args: ["info", "--cask", "--json=v2", "--"] + casks.map(\.1))
        let info = try? JSONDecoder().decode(BrewInfo.self, from: Data(details.text.utf8))
        let entries = casks.map { cask, name in
            let metadata = info?.casks.first { $0.full_token == name || $0.token == name }
            let tokenName = name.components(separatedBy: "/").last ?? name
            let names = (metadata?.name ?? []) + [tokenName]
            let artifactNames = metadata?.artifacts?.compactMap(\.appName) ?? []
            let keys = Set((names + artifactNames).map(nameKey))
            let app = apps.first { $0.names.contains(where: keys.contains) }
            return UpdatesEntry(
                source: .brew, sourceID: name, name: app?.name ?? names.first ?? name,
                installed: cask.installed, available: cask.current_version,
                appURL: app?.url, bundleID: app?.bundleID
            )
        }
        return Report(entries: entries, notes: [])
    }

    private static func storeUpdates(_ apps: [App]) async -> Report {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        guard let mas = executable("mas", in: brewPaths + path.components(separatedBy: ":")) else {
            return Report(entries: [], notes: ["App Store updates require the optional mas CLI."])
        }
        let result = await BrewRunner.read(executable: mas, args: ["outdated"])
        guard result.status == 0 else { return Report(entries: [], notes: ["App Store updates couldn’t be checked with mas."]) }
        let row = #/^\s*([0-9]+)\s+(.+?)\s+\(\s*(.+?)\s+(?:->|→)\s+(.+?)\s*\)\s*$/#
        let entries: [UpdatesEntry] = result.text.split(whereSeparator: \.isNewline).compactMap { line in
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
        return Report(entries: entries, notes: [])
    }
}

private final class UpdatesHTTPSRedirects: NSObject, URLSessionTaskDelegate {
    static func isHTTPS(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host != nil && url.user == nil && url.password == nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url.map(Self.isHTTPS) == true ? request : nil)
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
    private(set) var latest: UpdatesVersion?
    private var minimumSystem: String?
    private var maximumSystem: String?
    private var channel: String?
    private var sawFeed = false
    private let system: UpdatesVersion

    private init(system: UpdatesVersion) { self.system = system }

    static func parse(_ data: Data, system: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> UpdatesAppcast? {
        let version = "\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)"
        let delegate = UpdatesAppcast(system: UpdatesVersion(short: version))
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldResolveExternalEntities = false
        return parser.parse() && delegate.sawFeed ? delegate : nil
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes: [String: String]) {
        elements.append(name)
        text = ""
        if elements == ["rss", "channel"] { sawFeed = true }
        if elements == ["rss", "channel", "item"] {
            item = UpdatesVersion()
            enclosures.removeAll()
            minimumSystem = nil
            maximumSystem = nil
            channel = nil
        } else if name == "enclosure", elements.dropLast().last == "item" {
            enclosures.append(UpdatesVersion(short: value(attributes["sparkle:shortVersionString"]),
                                             build: value(attributes["sparkle:version"])))
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if let element = elements.last, ["sparkle:shortVersionString", "sparkle:version",
                                         "sparkle:minimumSystemVersion", "sparkle:maximumSystemVersion",
                                         "sparkle:channel"].contains(element) {
            text += string
        }
    }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        self.parser(parser, foundCharacters: String(decoding: data, as: UTF8.self))
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName qName: String?) {
        let parent = elements.dropLast().last
        elements.removeLast()
        if name == "item", parent == "channel", let item {
            let supported = minimumSystem.map { system.compare(to: UpdatesVersion(short: $0)) != .orderedAscending } ?? true
            let belowMaximum = maximumSystem.map { system.compare(to: UpdatesVersion(short: $0)) != .orderedDescending } ?? true
            for enclosure in enclosures where supported && belowMaximum && channel == nil {
                let candidate = UpdatesVersion(short: enclosure.short ?? item.short, build: enclosure.build ?? item.build)
                if candidate.display != nil,
                   latest.map({ candidate.compare(to: $0) == .orderedDescending }) ?? true {
                    latest = candidate
                }
            }
            self.item = nil
        } else if parent == "item", name == "sparkle:minimumSystemVersion" {
            minimumSystem = value(text)
        } else if parent == "item", name == "sparkle:maximumSystemVersion" {
            maximumSystem = value(text)
        } else if parent == "item", name == "sparkle:channel" {
            channel = value(text)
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
