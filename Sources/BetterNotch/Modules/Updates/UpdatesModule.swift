import Combine
import AppKit
import SwiftUI

@MainActor
final class UpdatesModule: NotchModule, ObservableObject {
    let id = "updates"
    let title = "App Updates"
    let symbol = "arrow.down.app.fill"
    let category = ModuleCategory.utilities
    let summary = "See updates for App Store, Homebrew and Sparkle apps in one list."
    let hasNotchTab = true
    let preferredHeight: CGFloat = 262

    @AppStorage(prefKey("updates", "intervalHours")) fileprivate var intervalHours = 6 {
        didSet { scheduleTimer() }
    }
    @AppStorage(prefKey("updates", "ignoredApps")) private var ignoredData = Data()

    @Published fileprivate private(set) var updates: [UpdatesEntry] = []
    @Published fileprivate private(set) var scanning = false
    @Published fileprivate private(set) var upgrading: Set<String> = []
    @Published fileprivate private(set) var status: String?
    @Published fileprivate private(set) var scanNotes: [String] = []
    @Published fileprivate private(set) var hasScanned = false

    private var running = false
    private var timer: Timer?
    private var scanTask: Task<UpdatesScanner.Report, Never>?
    private let brewRunner = BrewRunner()

    fileprivate var ignored: [String: String] {
        (try? JSONDecoder().decode([String: String].self, from: ignoredData)) ?? [:]
    }

    fileprivate var visible: [UpdatesEntry] {
        let ignored = self.ignored
        return updates.filter { ignored[$0.appKey] == nil }
    }

    var tabIsEmpty: Bool { hasScanned && !scanning && updates.isEmpty && status == nil }
    private var tabWatch: AnyCancellable?

    func start() {
        tabWatch = NotchTabEmptyWatch.make(moduleID: "updates", isEmpty: { [weak self] in self?.tabIsEmpty ?? false }, publishers: [objectWillChange.map { _ in () }.eraseToAnyPublisher()])
        guard !running else { return }
        running = true
        scheduleTimer()
        refresh()
    }

    func stop() {
        tabWatch = nil
        running = false
        timer?.invalidate()
        timer = nil
        scanTask?.cancel()
        scanTask = nil
        scanning = false
        brewRunner.cancelAll()
        upgrading = []
        operationID = nil
        status = nil
        LiveActivityCenter.shared.remove(id)
    }

    private func scheduleTimer() {
        timer?.invalidate()
        guard running else { return }
        timer = Timer.scheduledTimer(withTimeInterval: TimeInterval(max(1, intervalHours)) * 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    fileprivate func refresh() {
        guard running, scanTask == nil, upgrading.isEmpty else { return }
        scanning = true
        let task = Task.detached(priority: .utility) { await UpdatesScanner.scan() }
        scanTask = task
        Task { [weak self] in
            let result = await task.value
            guard let self, !task.isCancelled else { return }
            let previous = Set(updates.map(\.releaseKey))
            let hadScan = hasScanned
            updates = result.entries
            scanNotes = result.notes
            hasScanned = true
            scanning = false
            scanTask = nil
            let newCount = visible.filter { !previous.contains($0.releaseKey) }.count
            if hadScan && newCount > 0 { flash("\(newCount) new") }
        }
    }

    fileprivate func setIgnored(_ key: String, name: String?) {
        var list = ignored
        list[key] = name
        guard let data = try? JSONEncoder().encode(list) else { return }
        objectWillChange.send()
        ignoredData = data
    }

    fileprivate func act(on update: UpdatesEntry) {
        switch update.source {
        case .brew: break // Brew actions go through the list’s confirmation.
        case .store:
            if let url = URL(string: "macappstore://showUpdatesPage") { NSWorkspace.shared.open(url) }
        case .sparkle:
            if let url = update.appURL, !NSWorkspace.shared.open(url) { status = "Couldn’t open \(update.name)." }
        }
    }

    private var operationID: UUID?

    fileprivate func upgrade(_ entries: [UpdatesEntry]) {
        guard running, !scanning, upgrading.isEmpty, !entries.isEmpty,
              entries.allSatisfy({ $0.source == .brew && BrewParse.isPackageName($0.sourceID) }) else { return }
        upgrading = Set(entries.map(\.id))
        let jobID = UUID()
        operationID = jobID
        status = nil
        brewRunner.enqueue(BrewRunner.Job(label: "Upgrading casks…",
            steps: [.init(args: ["upgrade", "--cask", "--greedy", "--"] + entries.map(\.sourceID), echo: true)],
            onLine: { [weak self] line in
                guard let self, self.operationID == jobID else { return }
                self.status = line
            },
            onDone: { [weak self] outputs in
                guard let self, self.running, self.operationID == jobID else { return }
                self.operationID = nil
                self.upgrading = []
                let success = outputs.first?.status == 0
                self.status = success ? "Homebrew upgrade finished." :
                    (outputs.first?.failureDetail ?? "Homebrew couldn’t complete the upgrade.")
                self.flash(success ? "Finished" : "Failed")
                self.refresh()
            }))
    }

    private func flash(_ text: String) {
        LiveActivityCenter.shared.flash(LiveActivity(
            id: id,
            leading: AnyView(Image(systemName: symbol).foregroundStyle(Theme.accent)),
            trailing: AnyView(Text(text).font(.system(size: 11, weight: .semibold)))
        ))
    }

    func notchView() -> AnyView { AnyView(UpdatesList(module: self)) }
    func widgetView() -> AnyView? { AnyView(UpdatesWidget(module: self)) }
    func settingsView() -> AnyView? { AnyView(UpdatesSettings(module: self)) }
    func quickActions() -> [QuickAction] {
        [QuickAction(id: "updates.open", title: "Open App Updates", symbol: symbol) { Notch.open(tab: "updates") },
         QuickAction(id: "updates.refresh", title: "Check for App Updates", symbol: "arrow.clockwise") { [weak self] in self?.refresh() }]
    }
}

private struct UpdatesList: View {
    @ObservedObject var module: UpdatesModule
    @State private var pending: [UpdatesEntry] = []
    @State private var confirming = false

    var body: some View {
        let entries = module.visible
        let casks = entries.filter { $0.source == .brew }
        let busy = module.scanning || !module.upgrading.isEmpty
        VStack(spacing: 6) {
            NotchHeader("App Updates", subtitle: module.hasScanned ? "\(entries.count) update\(entries.count == 1 ? "" : "s")" : nil) {
                if module.scanning {
                    ProgressView().controlSize(.small).accessibilityLabel("Checking for updates")
                }
            } trailing: {
                if !casks.isEmpty {
                    NotchPillButton(title: "Update all casks", symbol: "arrow.down.circle") { confirm(casks) }
                        .disabled(busy)
                }
                NotchIconButton(symbol: "arrow.clockwise", size: 24, help: "Check for updates") { module.refresh() }
                    .accessibilityLabel("Check for updates")
                    .disabled(busy)
            }
            if let status = module.status ?? module.scanNotes.first {
                Text(status)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.secondary)
                    .lineLimit(1)
                    .notchHelp(([status] + module.scanNotes.filter { $0 != status }).joined(separator: "\n"))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if entries.isEmpty {
                Text(module.scanning ? "Checking for updates…" : (module.scanNotes.isEmpty ? "No available updates" : "No updates found on the sources checked"))
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(entries) { entry in row(entry, busy: busy) }
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .alert("Upgrade Homebrew casks?", isPresented: $confirming) {
            Button("Upgrade", role: .destructive) { module.upgrade(pending); pending = [] }
            Button("Cancel", role: .cancel) { pending = [] }
        } message: {
            Text(pending.count == 1 ? "Upgrade \(pending.first?.name ?? "this cask") on this Mac?"
                 : "Upgrade \(pending.count) Homebrew casks on this Mac?")
        }
    }

    private func confirm(_ entries: [UpdatesEntry]) { pending = entries; confirming = true }

    private func row(_ entry: UpdatesEntry, busy: Bool) -> some View {
        HStack(spacing: 8) {
            Group {
                if let icon = entry.icon { Image(nsImage: icon).resizable() }
                else { Image(systemName: "app.dashed").resizable().foregroundStyle(Theme.secondary) }
            }
            .scaledToFit()
            .frame(width: 26, height: 26)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name).font(.system(size: 12, weight: .medium)).lineLimit(1).notchHelp(entry.name)
                Text("\(entry.installed) → \(entry.available)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Theme.secondary)
                    .lineLimit(1)
                    .notchHelp("\(entry.installed) → \(entry.available)")
            }
            Spacer()
            Text(entry.source.rawValue)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Theme.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Theme.card, in: Capsule())
            if module.upgrading.contains(entry.id) {
                ProgressView().controlSize(.small).accessibilityLabel("Updating \(entry.name)")
            } else {
                NotchPillButton(title: entry.source == .brew ? "Update" : "Open", prominent: entry.source == .brew) {
                    if entry.source == .brew { confirm([entry]) } else { module.act(on: entry) }
                }
                    .accessibilityLabel(entry.source == .store ? "Open App Store updates" :
                        "\(entry.source == .brew ? "Update" : "Open") \(entry.name)")
                    .disabled((entry.source == .brew && busy) || (entry.source == .sparkle && entry.appURL == nil))
            }
        }
        .padding(.vertical, 5)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.divider).frame(height: 0.5) }
        .contextMenu { Button("Ignore \(entry.name)") { module.setIgnored(entry.appKey, name: entry.name) } }
    }
}

private struct UpdatesWidget: View {
    @ObservedObject var module: UpdatesModule
    @Environment(\.dashboardTitlesWidget) private var titled

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !titled {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.down.app").font(.system(size: 9)).foregroundStyle(Theme.blue)
                    Text("App Updates").font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.secondary).lineLimit(1)
                }
            }
            Text(module.hasScanned ? module.visible.count.formatted(.number.locale(BNFormat.locale)) : "—")
                .font(.system(size: 26, weight: .bold)).monospacedDigit()
                .foregroundStyle(.white)
            Text(module.scanning ? "Checking…" : (module.scanNotes.isEmpty ? "Available" : "Partial check"))
                .font(.system(size: 11))
                .foregroundStyle(Theme.secondary)
        }
        .notchHelp(module.scanNotes.joined(separator: "\n"))
    }
}

private struct UpdatesSettings: View {
    @ObservedObject var module: UpdatesModule

    var body: some View {
        let ignored = module.ignored
        Form {
            Section("Update checks") {
                Picker("Check for updates every", selection: $module.intervalHours) {
                    ForEach([1, 3, 6, 12, 24], id: \.self) { hours in
                        Text(hours == 1 ? "1 hour" : "\(hours) hours").tag(hours)
                    }
                }
                Button("Check Now") { module.refresh() }.disabled(module.scanning || !module.upgrading.isEmpty)
                Text("App Store checks use mas when installed. Sparkle checks use HTTPS feeds; open the app to install a Sparkle update.")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(module.scanNotes, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
            }
            Section("Ignore apps") {
                if module.visible.isEmpty && ignored.isEmpty {
                    Text("Apps appear here when an update is found.").foregroundStyle(.secondary)
                }
                ForEach(Dictionary(grouping: module.visible, by: \.appKey).values.compactMap(\.first)
                    .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) { entry in
                    Toggle(entry.name, isOn: Binding(get: { module.ignored[entry.appKey] != nil },
                                                     set: { module.setIgnored(entry.appKey, name: $0 ? entry.name : nil) }))
                }
                ForEach(ignored.keys.sorted { (ignored[$0] ?? $0).localizedStandardCompare(ignored[$1] ?? $1) == .orderedAscending },
                        id: \.self) { key in
                    Toggle(ignored[key] ?? key, isOn: Binding(get: { module.ignored[key] != nil },
                                                              set: { if !$0 { module.setIgnored(key, name: nil) } }))
                }
            }
        }
        .formStyle(.grouped)
    }
}
