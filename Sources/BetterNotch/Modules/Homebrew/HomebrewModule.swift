import Combine
import AppKit
import SwiftUI

@MainActor
final class HomebrewModule: NotchModule, ObservableObject {
    let id = "homebrew"
    let title = "Homebrew"
    let symbol = "mug.fill"
    let category = ModuleCategory.utilities
    let summary = "Search, install, update and remove formulae and casks without a terminal."
    let hasNotchTab = true
    let preferredHeight: CGFloat = 256

    @Published private(set) var brewPath: String?
    @Published private(set) var locating = true
    @Published private(set) var installed: [BrewPackage] = []
    @Published private(set) var outdated: [BrewPackage] = []
    @Published private(set) var results: [BrewPackage] = []
    @Published private(set) var hasLoaded = false
    /// Last line of output of the running command, or the outcome of the last one.
    @Published private(set) var status = ""
    /// Commands waiting or running, including the active one.
    @Published private(set) var queued = 0
    @Published private(set) var searching = false
    @Published private(set) var refreshError: String?
    @Published private(set) var operationError: String?
    @Published private(set) var searchError: String?
    @Published private(set) var mutating = false

    private let runner = BrewRunner()
    private let activityID = "homebrew.job"
    private var refreshTimer: Timer?
    @Published private(set) var refreshInFlight = false
    private var searchWork: DispatchWorkItem?
    private var searchRequest = UUID()
    private var searchInFlight = false
    private var pendingSearch: (term: String, request: UUID)?
    private var visible = 0
    private var lastChecked: Date?
    /// Bumped on stop() so callbacks from work that was cancelled are ignored.
    private var generation = 0

    // MARK: - Lifecycle

    var tabIsEmpty: Bool { hasLoaded && outdated.isEmpty && !mutating && queued == 0 && refreshError == nil && operationError == nil }
    private var tabWatch: AnyCancellable?

    func start() {
        tabWatch = NotchTabEmptyWatch.make(moduleID: "homebrew", isEmpty: { [weak self] in self?.tabIsEmpty ?? false }, publishers: [objectWillChange.map { _ in () }.eraseToAnyPublisher()])
        guard refreshTimer == nil else { return }
        let timer = Timer(timeInterval: 30 * 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.visible > 0 else { return }
                self.refresh()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
        refresh()
    }

    func stop() {
        tabWatch = nil
        refreshTimer?.invalidate()
        refreshTimer = nil
        searchWork?.cancel()
        searchWork = nil
        generation += 1
        runner.cancelAll()
        refreshInFlight = false
        queued = 0
        searching = false
        mutating = false
        searchInFlight = false
        pendingSearch = nil
        searchRequest = UUID()
        results = []
        LiveActivityCenter.shared.remove(activityID)
    }

    // MARK: - Reading state

    /// Re-reads installed and outdated packages. Safe to call often: a refresh already queued is not repeated.
    func refresh() {
        guard refreshTimer != nil, !refreshInFlight, !mutating else { return }
        refreshInFlight = true
        let generation = generation
        Task { [weak self] in
            let path = await Task.detached(priority: .utility) { BrewCLI.path }.value
            guard let self, self.generation == generation else { return }
            self.brewPath = path
            self.locating = false
            guard path != nil else {
                self.refreshInFlight = false
                self.hasLoaded = false
                self.installed = []; self.outdated = []
                return
            }
            self.loadPackages()
        }
    }

    func appear() {
        visible += 1
        if lastChecked.map({ Date().timeIntervalSince($0) >= 30 * 60 }) ?? true { refresh() }
    }

    func disappear() { visible = max(0, visible - 1) }

    private func loadPackages() {
        let steps = [
            BrewRunner.Step(args: ["list", "--formula", "--full-name"]),
            BrewRunner.Step(args: ["list", "--cask", "-1"]),
            BrewRunner.Step(args: ["info", "--json=v2", "--installed"]),
            BrewRunner.Step(args: ["outdated", "--json=v2"]),
        ]
        enqueue("Checking installed packages…", steps) { [weak self] outputs in
            guard let self else { return }
            guard outputs.count == steps.count, outputs.allSatisfy({ $0.status == 0 }) else {
                self.refreshInFlight = false
                self.refreshError = self.failureMessage(outputs)
                return
            }
            let generation = self.generation
            Task.detached(priority: .utility) {
                let installed = BrewParse.installed(
                    formulaNames: BrewParse.names(outputs[0].text),
                    caskNames: BrewParse.names(outputs[1].text),
                    infoJSON: outputs[2].text)
                let outdated = BrewParse.outdated(outputs[3].text)
                await MainActor.run { [weak self] in
                    guard let self, self.generation == generation else { return }
                    self.refreshInFlight = false
                    guard let installed, let outdated else {
                        self.refreshError = "Homebrew returned an unreadable package list."
                        return
                    }
                    self.lastChecked = Date()
                    self.hasLoaded = true
                    self.refreshError = nil
                    self.installed = installed
                    self.outdated = outdated
                    self.status = outdated.isEmpty
                        ? "Up to date · \(installed.count) packages"
                        : "\(outdated.count) outdated"
                    self.runSearch()
                }
            }
        }
    }

    func isInstalled(_ package: BrewPackage) -> Bool {
        installed.contains { $0.kind == package.kind && $0.name == package.name }
    }

    // MARK: - Changing packages

    func install(_ package: BrewPackage) {
        guard BrewParse.isPackageName(package.name) else { return }
        let args = ["install", "--\(package.kind.rawValue)", "--", package.name]
        perform("Installing \(package.name)…", args, success: "Installed \(package.name)", flashes: true)
    }

    func upgrade(_ package: BrewPackage) {
        guard BrewParse.isPackageName(package.name) else { return }
        let args = ["upgrade", "--\(package.kind.rawValue)", "--", package.name]
        perform("Upgrading \(package.name)…", args, success: "Upgraded \(package.name)", flashes: true)
    }

    func upgradeAll() {
        perform("Upgrading all packages…", ["upgrade"], success: "Upgraded all packages", flashes: true)
    }

    func uninstall(_ package: BrewPackage) {
        guard BrewParse.isPackageName(package.name) else { return }
        let args = ["uninstall", "--\(package.kind.rawValue)", "--", package.name]
        perform("Removing \(package.name)…", args, success: "Removed \(package.name)", flashes: false)
    }

    private func perform(_ label: String, _ args: [String], success: String, flashes: Bool) {
        guard brewPath != nil, !mutating, !refreshInFlight else { return }
        mutating = true
        operationError = nil
        enqueue(label, [BrewRunner.Step(args: args, echo: true)]) { [weak self] outputs in
            guard let self else { return }
            let ok = !outputs.isEmpty && outputs.allSatisfy { $0.status == 0 }
            let message = ok ? success : self.failureMessage(outputs)
            self.mutating = false
            self.status = message
            self.operationError = ok ? nil : message
            if flashes { self.flash(ok: ok, message) }
            self.refresh()
        }
    }

    // MARK: - Search

    /// Debounced: searches run 0.35 s after the user stops typing.
    func setSearch(_ text: String) {
        searchWork?.cancel()
        let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let request = UUID()
        searchRequest = request
        results = []
        pendingSearch = nil
        searchError = nil
        // A leading dash would be read by brew as an option.
        guard !term.isEmpty, !term.hasPrefix("-"), term.utf8.count <= 200 else {
            searching = false
            if !term.isEmpty { searchError = "Use up to 200 characters and don’t begin with a dash." }
            return
        }
        searching = true
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.searchRequest == request else { return }
                self.pendingSearch = (term, request)
                self.runSearch()
            }
        }
        searchWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    private func runSearch() {
        guard brewPath != nil, !searchInFlight, let (term, request) = pendingSearch else { return }
        pendingSearch = nil
        searchInFlight = true
        enqueue("Searching “\(term)”…", [BrewRunner.Step(args: ["search", "--", term])]) { [weak self] outputs in
            guard let self else { return }
            let output = outputs.first
            let generation = self.generation
            Task.detached(priority: .utility) {
                let found = BrewParse.search(output?.text ?? "")
                let noMatch = output?.failureDetail?.contains("No formulae or casks found") == true
                await MainActor.run { [weak self] in
                    guard let self, self.generation == generation else { return }
                    self.searchInFlight = false
                    if self.searchRequest == request {
                        self.searching = false
                        if output?.status == 0 || noMatch {
                            self.results = found
                            self.status = found.isEmpty ? "No results for “\(term)”" : "\(found.count) results"
                        } else {
                            self.searchError = self.failureMessage(outputs)
                        }
                    }
                    self.runSearch()
                }
            }
        }
    }

    // MARK: - Queue plumbing

    private func enqueue(_ label: String, _ steps: [BrewRunner.Step],
                         done: @escaping @MainActor ([BrewRunner.Output]) -> Void) {
        let gen = generation
        queued += 1
        runner.enqueue(BrewRunner.Job(
            label: label,
            steps: steps,
            onLine: { [weak self] line in
                guard let self, gen == self.generation else { return }
                self.status = line
            },
            onDone: { [weak self] outputs in
                guard let self, gen == self.generation else { return }
                self.queued = max(0, self.queued - 1)
                done(outputs)
            }))
    }

    private func failureMessage(_ outputs: [BrewRunner.Output]) -> String {
        let failed = outputs.last { $0.status != 0 }
        return failed?.failureDetail ?? "Homebrew command failed."
    }

    private func flash(ok: Bool, _ message: String) {
        LiveActivityCenter.shared.flash(LiveActivity(
            id: activityID,
            leading: AnyView(Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(ok ? Theme.accent : Color.orange)),
            trailing: AnyView(Text(message)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1))))
    }

    // MARK: - Module surface

    func notchView() -> AnyView { AnyView(BrewTabView(module: self)) }
    func widgetView() -> AnyView? { AnyView(BrewWidgetView(module: self)) }
    func settingsView() -> AnyView? { AnyView(BrewSettingsView(module: self)) }

    func quickActions() -> [QuickAction] {
        [QuickAction(id: "homebrew.open", title: "Open Homebrew", symbol: symbol,
                     keywords: ["brew", "install", "upgrade", "formula", "cask"]) { Notch.open(tab: "homebrew") },
         QuickAction(id: "homebrew.check", title: "Check Homebrew Updates", symbol: "arrow.clockwise",
                     keywords: ["brew", "outdated"]) { [weak self] in self?.refresh() }]
    }
}
