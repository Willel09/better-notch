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
    let preferredHeight: CGFloat = 230

    @Published private(set) var brewPath: String? = BrewCLI.path
    @Published private(set) var installed: [BrewPackage] = []
    @Published private(set) var outdated: [BrewPackage] = []
    @Published private(set) var results: [BrewPackage] = []
    @Published private(set) var hasLoaded = false
    /// Last line of output of the running command, or the outcome of the last one.
    @Published private(set) var status = ""
    /// Commands waiting or running, including the active one.
    @Published private(set) var queued = 0
    @Published private(set) var searching = false

    private let runner = BrewRunner()
    private let activityID = "homebrew.job"
    private var refreshTimer: Timer?
    private var refreshInFlight = false
    private var searchWork: DispatchWorkItem?
    private var searchTerm = ""
    /// Bumped on stop() so callbacks from work that was cancelled are ignored.
    private var generation = 0

    // MARK: - Lifecycle

    func start() {
        guard refreshTimer == nil else { return }
        refresh()
        let timer = Timer(timeInterval: 30 * 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    func stop() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        searchWork?.cancel()
        searchWork = nil
        generation += 1
        runner.cancelAll()
        refreshInFlight = false
        queued = 0
        searching = false
        LiveActivityCenter.shared.remove(activityID)
    }

    // MARK: - Reading state

    /// Re-reads installed and outdated packages. Safe to call often: a refresh already queued is not repeated.
    func refresh() {
        brewPath = BrewCLI.path
        guard brewPath != nil, !refreshInFlight else { return }
        refreshInFlight = true
        let steps = [
            BrewRunner.Step(args: ["list", "--formula"]),
            BrewRunner.Step(args: ["list", "--cask"]),
            BrewRunner.Step(args: ["info", "--json=v2", "--installed"]),
            BrewRunner.Step(args: ["outdated", "--json=v2"]),
        ]
        enqueue("Checking installed packages…", steps) { [weak self] outputs in
            guard let self else { return }
            self.refreshInFlight = false
            self.hasLoaded = true
            guard outputs.count == steps.count, outputs.allSatisfy({ $0.status == 0 }) else {
                self.status = self.failureMessage(outputs)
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
                    self.installed = installed
                    self.outdated = outdated
                    self.status = outdated.isEmpty
                        ? "Up to date · \(installed.count) packages"
                        : "\(outdated.count) outdated"
                }
            }
        }
    }

    func isInstalled(_ package: BrewPackage) -> Bool {
        installed.contains { $0.kind == package.kind && $0.name == package.name }
    }

    // MARK: - Changing packages

    func install(_ package: BrewPackage) {
        let args = package.kind == .cask ? ["install", "--cask", package.name] : ["install", package.name]
        perform("Installing \(package.name)…", args, success: "Installed \(package.name)", flashes: true)
    }

    func upgrade(_ package: BrewPackage) {
        let args = package.kind == .cask ? ["upgrade", "--cask", package.name] : ["upgrade", "--formula", package.name]
        perform("Upgrading \(package.name)…", args, success: "Upgraded \(package.name)", flashes: true)
    }

    func upgradeAll() {
        perform("Upgrading all packages…", ["upgrade"], success: "Upgraded all packages", flashes: true)
    }

    func uninstall(_ package: BrewPackage) {
        let args = package.kind == .cask ? ["uninstall", "--cask", package.name] : ["uninstall", package.name]
        perform("Removing \(package.name)…", args, success: "Removed \(package.name)", flashes: false)
    }

    private func perform(_ label: String, _ args: [String], success: String, flashes: Bool) {
        guard brewPath != nil else { return }
        enqueue(label, [BrewRunner.Step(args: args, echo: true)]) { [weak self] outputs in
            guard let self else { return }
            let ok = !outputs.isEmpty && outputs.allSatisfy { $0.status == 0 }
            let message = ok ? success : self.failureMessage(outputs)
            self.status = message
            if flashes { self.flash(ok: ok, message) }
            self.refresh()
        }
    }

    // MARK: - Search

    /// Debounced: searches run 0.35 s after the user stops typing.
    func setSearch(_ text: String) {
        searchWork?.cancel()
        let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
        searchTerm = term
        // A leading dash would be read by brew as an option.
        guard !term.isEmpty, !term.hasPrefix("-") else {
            results = []
            searching = false
            return
        }
        searching = true
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.runSearch(term) }
        }
        searchWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    private func runSearch(_ term: String) {
        guard brewPath != nil else {
            searching = false
            return
        }
        enqueue("Searching “\(term)”…", [BrewRunner.Step(args: ["search", term])]) { [weak self] outputs in
            guard let self, self.searchTerm == term else { return }
            let text = outputs.first?.text ?? ""
            let generation = self.generation
            Task.detached(priority: .utility) {
                let found = BrewParse.search(text)
                await MainActor.run { [weak self] in
                    guard let self, self.generation == generation, self.searchTerm == term else { return }
                    self.results = found
                    self.searching = false
                    self.status = found.isEmpty ? "No results for “\(term)”" : "\(found.count) results"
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
        return BrewParse.lastLine(failed?.text ?? "") ?? "Command failed"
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
