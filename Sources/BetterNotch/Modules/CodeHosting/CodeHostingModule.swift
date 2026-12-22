import Combine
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
    var preferredHeight: CGFloat {
        let cap: CGFloat = UserDefaults.standard.bool(forKey: CHConfig.key("tall")) ? 280 : 228
        let jira = items.filter { $0.provider == .jira }.count
        let reviews = items.filter { $0.provider != .jira && (filter == nil || $0.provider == filter) }
        let rows = max(reviews.count, jira)
        let body = max(112, CGFloat(rows) * 36 + CGFloat(problems.count) * 16 + 6)
        return min(24 + 6 + body, cap)
    }
    private var heightWatch: AnyCancellable?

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
    private var configurationTask: Task<Void, Never>?
    private var viewCount = 0
    @Published private(set) var savedTokens: Set<CHProvider> = []
    @Published private(set) var editingTokens: Set<CHProvider> = []
    private let keychainQueue = DispatchQueue(label: "betternotch.codehosting.keychain", qos: .utility)

    var tabIsEmpty: Bool { items.isEmpty && problems.isEmpty && !loading }
    private var tabWatch: AnyCancellable?

    func start() {
        tabWatch = NotchTabEmptyWatch.make(moduleID: "codehosting", isEmpty: { [weak self] in self?.tabIsEmpty ?? false }, publishers: [objectWillChange.map { _ in () }.eraseToAnyPublisher()])
        heightWatch = NotchHeightWatch.make(moduleID: "codehosting", height: { [weak self] in self?.preferredHeight ?? 150 }, publishers: [objectWillChange.map { _ in () }.eraseToAnyPublisher()])
        guard !started else { return }
        started = true
        readTokenStatus()
        refresh()
        restartTimer()
    }

    func stop() {
        tabWatch = nil
        heightWatch = nil
        started = false
        timer?.invalidate(); timer = nil
        refreshTask?.cancel(); refreshTask = nil
        configurationTask?.cancel(); configurationTask = nil
        loading = false
        known = nil
        LiveActivityCenter.shared.remove("codehosting.new")
    }

    private func restartTimer() {
        timer?.invalidate()
        guard started else { return }
        let t = Timer(timeInterval: TimeInterval(max(1, intervalMinutes)) * 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.viewCount > 0 || self.notifyNew else { return }
                self.refresh()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    var config: CHConfig { CHConfig.current }
    var enabledProviders: [CHProvider] { CHProvider.allCases.filter { config.enabled.contains($0) } }

    /// Keychain problems are kept apart from fetch errors so a refresh never hides them.
    private var keychainProblems: [CHProvider: String] = [:]

    func appear() {
        viewCount += 1
        if !loading, lastRefresh.map({ Date().timeIntervalSince($0) > TimeInterval(max(1, intervalMinutes)) * 60 }) ?? true {
            refresh()
        }
    }

    func disappear() { viewCount = max(0, viewCount - 1) }

    func readTokenStatus() {
        keychainQueue.async { [weak self] in
            let states = CHProvider.allCases.map { ($0, CHKeychain.presence($0)) }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                for (provider, result) in states {
                    switch result {
                    case .success(true): self.savedTokens.insert(provider)
                    case .success(false): self.savedTokens.remove(provider)
                    case .failure(let error): self.reportKeychain(provider, error.message)
                    }
                }
            }
        }
    }

    @discardableResult
    func editToken(_ p: CHProvider, replacement: String?) async -> Bool {
        guard !editingTokens.contains(p) else { return false }
        let stored: CHKeychain.Stored?
        if let replacement {
            let value = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, value.utf8.allSatisfy({ (33...126).contains($0) }) else {
                reportKeychain(p, "the token contains invalid characters and was not saved.")
                return false
            }
            guard let origin = config.origin(for: p) else {
                reportKeychain(p, "set a valid https URL before saving the token. Nothing was saved.")
                return false
            }
            stored = CHKeychain.Stored(secret: value, origin: origin)
        } else {
            stored = nil
        }
        editingTokens.insert(p)
        invalidateRefresh()
        let status = await withCheckedContinuation { continuation in
            keychainQueue.async {
                let result = stored.map { CHKeychain.write(p, $0) } ?? CHKeychain.delete(p)
                continuation.resume(returning: result)
            }
        }
        editingTokens.remove(p)
        guard status == errSecSuccess else {
            reportKeychain(p, "couldn't \(stored == nil ? "remove" : "save") the token: \(CHKeychain.describe(status)).")
            refresh()
            return false
        }
        if stored != nil { savedTokens.insert(p) } else { savedTokens.remove(p) }
        if keychainProblems.removeValue(forKey: p) != nil { problems[p] = nil }
        items.removeAll { $0.provider == p }
        if p == .github { tokenSource = "" }
        refresh()
        return true
    }

    private func reportKeychain(_ p: CHProvider, _ msg: String) {
        keychainProblems[p] = "\(p.title): \(msg)"
        problems.merge(keychainProblems) { $1 }
    }

    var visibleItems: [PRItem] { filter.map { f in items.filter { $0.provider == f } } ?? items }

    func count(_ p: CHProvider) -> Int { items.filter { $0.provider == p && !$0.mine }.count }

    var reviewCount: Int { items.filter { $0.provider != .jira && !$0.mine }.count }

    private func invalidateRefresh() {
        refreshTask?.cancel()
        refreshTask = nil
        loading = false
    }

    func configurationChanged() {
        invalidateRefresh()
        configurationTask?.cancel()
        let enabled = config.enabled
        // Rows and Jira actions must not keep pointing at a previous account or host.
        items = []
        problems = keychainProblems
        known = nil
        lastRefresh = nil
        tokenSource = ""
        if let filter, !enabled.contains(filter) { self.filter = nil }
        configurationTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            self?.configurationTask = nil
            self?.refresh()
        }
    }

    func refresh() {
        guard started, !loading, editingTokens.isEmpty else { return }
        configurationTask?.cancel(); configurationTask = nil
        let cfg = config
        guard !cfg.enabled.isEmpty else {
            items = []; problems = keychainProblems
            status = "Turn on a provider in Settings → Code Hosting."; return
        }
        loading = true
        refreshTask = Task { [weak self] in
            let result = await CodeHostingModule.fetchAll(cfg: cfg)
            guard let self, !Task.isCancelled else { return }
            guard self.config == cfg else { self.configurationChanged(); return }
            self.finish(result.0, result.1, result.2)
        }
    }

    nonisolated private static func fetchAll(cfg: CHConfig) async -> ([PRItem], [CHProvider: String], String) {
        var problems: [CHProvider: String] = [:]
        var all: [PRItem] = []
        var ghSource = ""
        await withTaskGroup(of: (CHProvider, Result<[PRItem], Error>, String).self) { group in
            for p in cfg.enabled {
                group.addTask {
                    var secret: String
                    switch cfg.boundSecret(p) {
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
                        try Task.checkCancellation()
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
        let stale = items.filter { problems[$0.provider] != nil }
        let combined = list + stale
        let reviews = Set(combined.filter { $0.provider != .jira && !$0.mine }.map(\.id))
        if let known, notifyNew {
            let fresh = reviews.subtracting(known)
            if !fresh.isEmpty { announce(fresh.count, list.first { fresh.contains($0.id) }) }
        }
        known = reviews
        items = combined
        self.problems = problems.merging(keychainProblems) { _, keychain in keychain }
        tokenSource = ghSource
        lastRefresh = Date()
        loading = false
        refreshTask = nil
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
    nonisolated private static func jiraToken(_ cfg: CHConfig) async -> Result<String, CHError> {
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
        switch await Self.jiraToken(cfg) { case .success(let t): token = t; case .failure(let e): return .failure(e) }
        do { return .success(try await CHAPI.jiraTransitions(key: key, token: token, cfg: cfg)) }
        catch { return .failure(error) }
    }

    func move(_ key: String, to t: JiraTransition) async -> String? {
        let cfg = config
        guard started, cfg.enabled.contains(.jira), !editingTokens.contains(.jira) else { return "Jira is unavailable." }
        let token: String
        switch await Self.jiraToken(cfg) { case .success(let v): token = v; case .failure(let e): return e.localizedDescription }
        guard started, config.jiraBase == cfg.jiraBase, config.jiraEmail == cfg.jiraEmail,
              config.enabled.contains(.jira), !editingTokens.contains(.jira) else { return "Jira settings changed. Reopen this issue." }
        do {
            try await CHAPI.jiraTransition(key: key, transitionID: t.id, token: token, cfg: cfg)
            guard started, !Task.isCancelled, config.jiraBase == cfg.jiraBase else { return nil }
            if let i = items.firstIndex(where: { $0.issueKey == key }) { items[i].status = t.to }
            invalidateRefresh()
            refresh()
            return nil
        } catch { return error.localizedDescription }
    }

    func detail(_ key: String) async -> Result<JiraDetail, Error> {
        let cfg = config
        let token: String
        switch await Self.jiraToken(cfg) { case .success(let t): token = t; case .failure(let e): return .failure(e) }
        do { return .success(try await CHAPI.jiraDetail(key: key, token: token, cfg: cfg)) }
        catch { return .failure(error) }
    }

    // MARK: NotchModule

    func notchView() -> AnyView { AnyView(PRListView(module: self)) }

    func widgetView() -> AnyView? { AnyView(PRWidget(module: self)) }

    func settingsView() -> AnyView? { AnyView(PRSettings(module: self)) }

    func quickActions() -> [QuickAction] {
        var list = [QuickAction(id: "codehosting.refresh", title: "Refresh code reviews", symbol: "arrow.triangle.pull",
                                keywords: ["github", "gitlab", "bitbucket", "jira", "review", "pull request", "merge request"]) { [weak self] in self?.refresh() }]
        list.append(QuickAction(id: "codehosting.window", title: "Toggle Code Hosting window", symbol: "macwindow",
                                keywords: ["reviews", "window"]) { [weak self] in if let self { ModuleWindow.toggle(self) } })
        for item in items.prefix(10) {
            list.append(QuickAction(id: "codehosting.open.\(item.id)", title: "\(item.ref) \(item.title)", symbol: item.provider == .jira ? "checklist" : "arrow.triangle.pull",
                                    keywords: [item.repo.lowercased(), item.provider.rawValue]) { NSWorkspace.shared.open(item.url) })
        }
        return list
    }
}
