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
    let preferredHeight: CGFloat = 240

    @AppStorage(prefKey("updates", "intervalHours")) fileprivate var intervalHours = 6 {
        didSet { scheduleTimer() }
    }
    @AppStorage(prefKey("updates", "ignoredApps")) private var ignoredData = Data()

    @Published fileprivate private(set) var updates: [UpdatesEntry] = []
    @Published fileprivate private(set) var scanning = false
    @Published fileprivate private(set) var upgrading: Set<String> = []
    @Published fileprivate private(set) var status: String?

    private var running = false
    private var timer: Timer?
    private var scanTask: Task<[UpdatesEntry], Never>?

    fileprivate var ignored: [String: String] {
        (try? JSONDecoder().decode([String: String].self, from: ignoredData)) ?? [:]
    }

    fileprivate var visible: [UpdatesEntry] {
        let ignored = self.ignored
        return updates.filter { ignored[$0.appKey] == nil }
    }

    func start() {
        guard !running else { return }
        running = true
        scheduleTimer()
        refresh()
    }

    func stop() {
        running = false
        timer?.invalidate()
        timer = nil
        scanTask?.cancel()
        scanTask = nil
        scanning = false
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
            updates = result
            scanning = false
            scanTask = nil
            let newCount = visible.filter { !previous.contains($0.releaseKey) }.count
            if newCount > 0 { flash("\(newCount) new") }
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
        case .brew: upgrade([update])
        case .store:
            if let url = URL(string: "macappstore://showUpdatesPage") { NSWorkspace.shared.open(url) }
        case .sparkle:
            if let url = update.appURL { NSWorkspace.shared.open(url) }
        }
    }

    fileprivate func upgrade(_ entries: [UpdatesEntry]) {
        guard running, !scanning, upgrading.isEmpty, !entries.isEmpty else { return }
        upgrading = Set(entries.map(\.id))
        status = nil
        let tokens = entries.map(\.sourceID)
        // Let an active installation finish even if the module is disabled.
        let task = Task.detached(priority: .userInitiated) {
            UpdatesScanner.brew(["upgrade", "--cask"] + tokens).status == 0
        }
        Task { [weak self] in
            let success = await task.value
            guard let self else { return }
            upgrading = []
            guard running else { return }
            status = success ? "Homebrew upgrade finished." : "Homebrew couldn’t complete the upgrade."
            flash(success ? "Finished" : "Failed")
            refresh()
        }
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
}

private struct UpdatesList: View {
    @ObservedObject var module: UpdatesModule

    var body: some View {
        let entries = module.visible
        let casks = entries.filter { $0.source == .brew }
        let busy = module.scanning || !module.upgrading.isEmpty
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Text("App Updates").font(.system(size: 13, weight: .semibold))
                if module.scanning {
                    ProgressView().controlSize(.small).accessibilityLabel("Checking for updates")
                }
                Spacer()
                if !casks.isEmpty {
                    Button("Update all brew casks") { module.upgrade(casks) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(busy)
                }
                NotchIconButton(symbol: "arrow.clockwise", help: "Check for updates") { module.refresh() }
                    .accessibilityLabel("Check for updates")
                    .disabled(busy)
            }
            if let status = module.status {
                Text(status)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if entries.isEmpty {
                Text(module.scanning ? "Checking for updates…" : "No available updates")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(entries) { entry in row(entry, busy: busy) }
                    }
                }
            }
        }
        .padding(.horizontal, 10)
    }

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
                Text(entry.name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                Text("\(entry.installed) → \(entry.available)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Theme.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Text(entry.source.rawValue)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Theme.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(Theme.card, in: Capsule())
            if module.upgrading.contains(entry.id) {
                ProgressView().controlSize(.small).accessibilityLabel("Updating \(entry.name)")
            } else {
                Button(entry.source == .brew ? "Update" : "Open") { module.act(on: entry) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel(entry.source == .store ? "Open App Store updates" :
                        "\(entry.source == .brew ? "Update" : "Open") \(entry.name)")
                    .disabled(entry.source == .brew && busy)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct UpdatesWidget: View {
    @ObservedObject var module: UpdatesModule

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("App Updates", systemImage: module.symbol).font(.system(size: 11, weight: .semibold))
            Text(module.visible.count, format: .number)
                .font(.system(size: 26, weight: .semibold, design: .rounded))
                .foregroundStyle(Theme.accent)
            Text(module.scanning ? "Checking…" : "Available")
                .font(.system(size: 11))
                .foregroundStyle(Theme.secondary)
        }
    }
}

private struct UpdatesSettings: View {
    @ObservedObject var module: UpdatesModule

    var body: some View {
        let ignored = module.ignored
        Form {
            Picker("Check for updates every", selection: $module.intervalHours) {
                ForEach([1, 3, 6, 12, 24], id: \.self) { hours in
                    Text(hours == 1 ? "1 hour" : "\(hours) hours").tag(hours)
                }
            }
            Section("Ignore apps") {
                if module.visible.isEmpty && ignored.isEmpty {
                    Text("Apps appear here when an update is found.").foregroundStyle(.secondary)
                }
                ForEach(module.visible) { entry in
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
