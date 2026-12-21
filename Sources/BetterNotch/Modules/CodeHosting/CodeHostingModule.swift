import AppKit
import SwiftUI

/// GitHub pull requests, GitLab merge requests, Bitbucket pull requests and Jira issues in one list.
@MainActor
final class CodeHostingModule: NotchModule, ObservableObject {
    let id = "codehosting"
    let title = "Code Hosting"
    let symbol = "arrow.triangle.pull"
    let category = ModuleCategory.dev
    let summary = "Reviews from GitHub, GitLab and Bitbucket, plus your Jira issues, right in the notch."
    let hasNotchTab = true
    var preferredHeight: CGFloat { UserDefaults.standard.bool(forKey: CHConfig.key("tall")) ? 250 : 200 }

    @AppStorage(prefKey("codehosting", "includeMine")) var includeMine = false
    @AppStorage(prefKey("codehosting", "notifyNew")) var notifyNew = true
    @AppStorage(prefKey("codehosting", "interval")) var intervalMinutes = 5 { didSet { restartTimer() } }

    @Published private(set) var items: [PRItem] = []
    @Published private(set) var status = "Not loaded"
    /// Last error per provider (nil = OK).
    @Published private(set) var problems: [CHProvider: String] = [:]
    @Published private(set) var loading = false
    @Published private(set) var lastRefresh: Date?
    @Published private(set) var tokenSource = ""   // GitHub: "keychain", "gh" or ""
    @Published var filter: CHProvider? = nil

    private var timer: Timer?
    private var started = false
    private var known: Set<String>?
    private var refreshTask: Task<Void, Never>?

    func start() {
        guard !started else { return }
        started = true
        refresh()
        restartTimer()
    }

    func stop() {
        started = false
        timer?.invalidate(); timer = nil
        refreshTask?.cancel(); refreshTask = nil
        loading = false
        LiveActivityCenter.shared.remove("codehosting.new")
    }

    private func restartTimer() {
        timer?.invalidate()
        guard started else { return }
        let t = Timer(timeInterval: TimeInterval(max(1, intervalMinutes) * 60), repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    var config: CHConfig { CHConfig.current }
    var enabledProviders: [CHProvider] { CHProvider.allCases.filter { config.enabled.contains($0) } }

    /// Keychain problems are kept apart from fetch errors so a refresh never hides them.
    private var keychainProblems: [CHProvider: String] = [:]

    var storedToken: String { secret(.github) }
    func saveToken(_ t: String) { saveSecret(.github, t) }

    /// For the settings field only. Never sent anywhere from here.
    func secret(_ p: CHProvider) -> String {
        switch CHKeychain.read(p) {
        case .value(let s): return s.secret
        case .none: return ""
        case .failure(let st):
            reportKeychain(p, "couldn't read the saved token: \(CHKeychain.describe(st)).")
            return ""
        }
    }

    /// Saves (or, when empty, removes) a secret bound to the origin configured right now.
    func saveSecret(_ p: CHProvider, _ s: String) {
        let value = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty {
            if case .failure = CHKeychain.read(p) {
                reportKeychain(p, "the Keychain couldn't be read, so nothing was removed.")
                return
            }
            let st = CHKeychain.delete(p)
            if st == errSecSuccess { keychainProblems[p] = nil } else { reportKeychain(p, "couldn't remove the token: \(CHKeychain.describe(st)).") }
        } else {
            guard !value.contains(where: { $0.isNewline || $0 == "\0" }) else {
                reportKeychain(p, "the token contains invalid characters and was not saved.")
                return
            }
            guard let origin = config.origin(for: p) else {
                reportKeychain(p, "set a valid https URL before saving the token. Nothing was saved.")
                return
            }
            let st = CHKeychain.write(p, CHKeychain.Stored(secret: value, origin: origin))
            if st == errSecSuccess { keychainProblems[p] = nil } else { reportKeychain(p, "couldn't save the token: \(CHKeychain.describe(st)). The previous token was kept.") }
        }
        refresh()
    }

    private func reportKeychain(_ p: CHProvider, _ msg: String) {
        keychainProblems[p] = "\(p.title): \(msg)"
        problems.merge(keychainProblems) { $1 }
    }

    var visibleItems: [PRItem] { filter.map { f in items.filter { $0.provider == f } } ?? items }

    func count(_ p: CHProvider) -> Int { items.filter { $0.provider == p && !$0.mine }.count }

    var reviewCount: Int { items.filter { $0.provider != .jira && !$0.mine }.count }

    func refresh() {
        guard !loading else { return }
        let cfg = config
        guard !cfg.enabled.isEmpty else {
            items = []; status = "Turn on a provider in Settings → Code Hosting."; return
        }
        loading = true
        // Secrets are resolved here, bound to the configured origin; mismatches become errors, never requests.
        var secrets: [CHProvider: Result<String?, CHError>] = [:]
        for p in cfg.enabled { secrets[p] = cfg.boundSecret(p) }
        refreshTask = Task { [weak self] in
            let result = await Task.detached(priority: .utility) { () -> ([PRItem], [CHProvider: String], String) in
                await CodeHostingModule.fetchAll(cfg: cfg, secrets: secrets)
            }.value
            guard let self, !Task.isCancelled else { return }
            self.finish(result.0, result.1, result.2)
        }
    }

    nonisolated private static func fetchAll(cfg: CHConfig, secrets: [CHProvider: Result<String?, CHError>]) async -> ([PRItem], [CHProvider: String], String) {
        var problems: [CHProvider: String] = [:]
        var all: [PRItem] = []
        var ghSource = ""
        await withTaskGroup(of: (CHProvider, Result<[PRItem], Error>, String).self) { group in
            for p in cfg.enabled {
                group.addTask {
                    var secret: String
                    switch secrets[p] ?? .success(nil) {
                    case .failure(let e): return (p, .failure(e), "")
                    case .success(let v): secret = v ?? ""
                    }
                    var source = secret.isEmpty ? "" : "keychain"
                    if p == .github && secret.isEmpty {
                        for gh in ["/opt/homebrew/bin/gh", "/usr/local/bin/gh", "/usr/bin/gh"] where FileManager.default.isExecutableFile(atPath: gh) {
                            let r = Shell.run(gh, ["auth", "token", "--hostname", "github.com"])
                            let tok = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
                            if r.status == 0, !tok.isEmpty, !tok.contains(where: { $0.isWhitespace }) { secret = tok; source = "gh"; break }
                        }
                    }
                    guard !secret.isEmpty else {
                        let hint = p == .github ? "add a token or run `gh auth login`." : "add a token in Settings."
                        return (p, .failure(CHError(message: "\(p.title): \(hint)")), source)
                    }
                    do {
                        let list: [PRItem]
                        switch p {
                        case .github: list = try await CHAPI.github(token: secret, cfg: cfg)
                        case .gitlab: list = try await CHAPI.gitlab(token: secret, cfg: cfg)
                        case .bitbucket: list = try await CHAPI.bitbucket(secret: secret, cfg: cfg)
                        case .jira: list = try await CHAPI.jira(token: secret, cfg: cfg)
                        }
                        return (p, .success(list), source)
                    } catch {
                        return (p, .failure(error), source)
                    }
                }
            }
            for await (p, r, source) in group {
                if p == .github { ghSource = source }
                switch r {
                case .success(let list): all += list
                case .failure(let e): problems[p] = e.localizedDescription
                }
            }
        }
        // Reviews first (newest first), then my own, then Jira by last update.
        all.sort { a, b in
            if (a.provider == .jira) != (b.provider == .jira) { return b.provider == .jira }
            if a.mine != b.mine { return !a.mine }
            return a.created > b.created
        }
        return (all, problems, ghSource)
    }

    private func finish(_ list: [PRItem], _ problems: [CHProvider: String], _ ghSource: String) {
        let reviews = Set(list.filter { $0.provider != .jira && !$0.mine }.map(\.id))
        if let known, notifyNew {
            let fresh = reviews.subtracting(known)
            if !fresh.isEmpty { announce(fresh.count, list.first { fresh.contains($0.id) }) }
        }
        known = reviews
        items = list
        self.problems = problems.merging(keychainProblems) { _, keychain in keychain }
        tokenSource = ghSource
        lastRefresh = Date()
        loading = false
        status = list.isEmpty ? (problems.isEmpty ? "Nothing waiting on you" : problems.values.sorted().joined(separator: "\n")) : ""
    }

    private func announce(_ n: Int, _ first: PRItem?) {
        LiveActivityCenter.shared.flash(LiveActivity(
            id: "codehosting.new", priority: 100,
            leading: AnyView(Image(systemName: "arrow.triangle.pull").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.accent)),
            trailing: AnyView(Text(n == 1 ? (first.map { "\($0.provider.badge) \($0.ref)" } ?? "1 review") : "\(n) reviews")
                .font(.system(size: 11, weight: .semibold)).foregroundStyle(.white).lineLimit(1))),
            seconds: 4)
    }

    // MARK: Jira actions

    /// Jira secret for the configured site, or an error (never sent to another host).
    private func jiraToken(_ cfg: CHConfig) -> Result<String, CHError> {
        switch cfg.boundSecret(.jira) {
        case .failure(let e): return .failure(e)
        case .success(let v):
            guard let v, !v.isEmpty else { return .failure(CHError(message: "Jira: add an API token in Settings.")) }
            return .success(v)
        }
    }

    func transitions(for key: String) async -> Result<[JiraTransition], Error> {
        let cfg = config
        let token: String
        switch jiraToken(cfg) { case .success(let t): token = t; case .failure(let e): return .failure(e) }
        return await Task.detached { () -> Result<[JiraTransition], Error> in
            do { return .success(try await CHAPI.jiraTransitions(key: key, token: token, cfg: cfg)) } catch { return .failure(error) }
        }.value
    }

    func move(_ key: String, to t: JiraTransition) async -> String? {
        let cfg = config
        let token: String
        switch jiraToken(cfg) { case .success(let v): token = v; case .failure(let e): return e.localizedDescription }
        let err = await Task.detached { () -> String? in
            do { try await CHAPI.jiraTransition(key: key, transitionID: t.id, token: token, cfg: cfg); return nil } catch { return error.localizedDescription }
        }.value
        if err == nil {
            if let i = items.firstIndex(where: { $0.issueKey == key }) { items[i].status = t.to }
            refreshSoon()
        }
        return err
    }

    func detail(_ key: String) async -> Result<JiraDetail, Error> {
        let cfg = config
        let token: String
        switch jiraToken(cfg) { case .success(let t): token = t; case .failure(let e): return .failure(e) }
        return await Task.detached { () -> Result<JiraDetail, Error> in
            do { return .success(try await CHAPI.jiraDetail(key: key, token: token, cfg: cfg)) } catch { return .failure(error) }
        }.value
    }

    private func refreshSoon() {
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            self?.refresh()
        }
    }

    // MARK: NotchModule

    func notchView() -> AnyView { AnyView(PRListView(module: self)) }

    func widgetView() -> AnyView? { AnyView(PRWidget(module: self)) }

    func settingsView() -> AnyView? { AnyView(PRSettings(module: self)) }

    func quickActions() -> [QuickAction] {
        var list = [QuickAction(id: "codehosting.refresh", title: "Refresh code reviews", symbol: "arrow.triangle.pull",
                                keywords: ["github", "gitlab", "bitbucket", "jira", "review", "pull request", "merge request"]) { [weak self] in self?.refresh() }]
        list.append(QuickAction(id: "codehosting.window", title: "Open Code Hosting window", symbol: "macwindow",
                                keywords: ["reviews", "window"]) { [weak self] in if let self { ModuleWindow.toggle(self) } })
        for item in items.prefix(10) {
            list.append(QuickAction(id: "codehosting.open.\(item.id)", title: "\(item.ref) \(item.title)", symbol: item.provider == .jira ? "checklist" : "arrow.triangle.pull",
                                    keywords: [item.repo.lowercased(), item.provider.rawValue]) { NSWorkspace.shared.open(item.url) })
        }
        return list
    }
}
