import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

fileprivate enum UtilitiesTab: String, CaseIterable, Identifiable {
    case apps = "Quit Apps", ports = "Ports", uninstall = "Uninstaller", cleaner = "Cleaner"
    var id: String { rawValue }
}

fileprivate enum UtilitiesCleanerPage: String, CaseIterable {
    case cache = "Caches & Logs"
    case downloads = "Messaging Downloads"
}

fileprivate enum UtilitiesConfirmation {
    case stop(UtilitiesPort), trashApps([UtilitiesFile]), clean([UtilitiesFile]), trashDownloads([UtilitiesDownload])
    case forceQuit([NSRunningApplication])

    var title: String {
        switch self {
        case .stop(let port): "Stop \(port.process) (PID \(port.pid))?"
        case .trashApps: "Move the selected items to Trash?"
        case .clean(let files): "Move \(files.count) reviewed cache or log item\(files.count == 1 ? "" : "s") to Trash?"
        case .trashDownloads(let files): "Move \(files.count) selected download\(files.count == 1 ? "" : "s") to Trash?"
        case .forceQuit(let apps): "Force quit \(apps.count) app\(apps.count == 1 ? "" : "s")?"
        }
    }

    var button: String {
        switch self {
        case .stop: "Stop Process"
        case .trashApps, .clean, .trashDownloads: "Move to Trash"
        case .forceQuit: "Force Quit"
        }
    }

    var details: String? {
        let files: [String]
        switch self {
        case .trashDownloads(let downloads): files = downloads.map { $0.url.lastPathComponent }
        case .trashApps(let items), .clean(let items): files = items.map(\.name)
        case .forceQuit: return "Unsaved changes may be lost."
        case .stop: return "The selected process will receive a termination signal."
        }
        let names = files.prefix(3).joined(separator: ", ")
        return files.count > 3 ? "\(names), and \(files.count - 3) more" : names
    }
}

@MainActor
final class UtilitiesModule: NotchModule, ObservableObject, NotchDropZoneProvider {
    let id = "utilities"
    let title = "App Tools"
    let symbol = "wrench.and.screwdriver.fill"
    let category = ModuleCategory.utilities
    let summary = "Uninstaller, cache cleaner, port manager and quit-all in one place."
    let hasNotchTab = true
    var preferredHeight: CGFloat {
        func list(_ n: Int) -> CGFloat { n == 0 ? 18 : CGFloat(n) * 37 }
        var body: CGFloat
        if confirmation != nil { body = 96 }
        else {
            switch tab {
            case .apps: body = list(running.count) + 5 + 22
            case .ports: body = list(ports.count)
            case .uninstall: body = chosenApp == nil ? 19 + list(applications.count) : 27 + list(leftovers.count) + 27
            case .cleaner:
                body = 30 + (cleanerPage == .cache ? list(folders.count) + 27 : 27 + list(downloads.count) + 27)
            }
        }
        if scanning || working || !message.isEmpty { body += 18 }
        return min(max(24 + 6 + body + 4, 100), 260)
    }
    private var heightWatch: AnyCancellable?
    var permissions: [PermissionKind] { [.fullDiskAccess] + (finderTools.enabled ? [.automation] : []) }
    let dropZoneOrder = 50

    @Published fileprivate var tab: UtilitiesTab = .apps {
        didSet {
            guard tab != oldValue else { return }
            confirmation = nil
            message = ""
            refresh()
        }
    }
    @Published fileprivate private(set) var running: [NSRunningApplication] = []
    @Published fileprivate private(set) var ports: [UtilitiesPort] = []
    @Published fileprivate private(set) var applications: [UtilitiesFile] = []
    @Published fileprivate private(set) var leftovers: [UtilitiesFile] = []
    @Published fileprivate private(set) var folders: [UtilitiesFile] = []
    @Published fileprivate private(set) var downloads: [UtilitiesDownload] = []
    @Published fileprivate private(set) var unavailableFolders = 0
    @Published fileprivate var cleanerPage: UtilitiesCleanerPage = .cache {
        didSet {
            guard cleanerPage != oldValue, tab == .cleaner else { return }
            confirmation = nil
            message = ""
            refresh()
        }
    }
    @Published fileprivate private(set) var chosenApp: URL?
    @Published fileprivate var selectedLeftovers: Set<URL> = []
    @Published fileprivate var selectedFolders: Set<URL> = []
    @Published fileprivate var selectedDownloads: Set<URL> = []
    @Published fileprivate var confirmation: UtilitiesConfirmation?
    @Published fileprivate private(set) var message = ""
    @Published fileprivate private(set) var scanning = false
    @Published fileprivate private(set) var working = false

    private var scan: Task<Void, Never>?
    private var active = false
    private var visible = false
    private var reviewSession = 0
    private let finderTools = FinderTools()
    fileprivate let downloadPreferences = UtilitiesDownloadPreferences()
    fileprivate let reviewReminder = UtilitiesReviewReminder()

    func start() {
        heightWatch = NotchHeightWatch.make(moduleID: id, height: { [weak self] in self?.preferredHeight ?? 150 },
                                            publishers: [objectWillChange.map { _ in () }.eraseToAnyPublisher()])
        guard !active else { return }
        active = true
        finderTools.start()
        reviewReminder.start()
        downloadPreferences.onChange = { [weak self] in self?.downloadPreferencesChanged() }
        refresh()
    }

    func stop() {
        heightWatch = nil
        active = false
        reviewSession += 1
        scan?.cancel()
        scan = nil
        scanning = false
        confirmation = nil
        message = ""
        running = []
        ports = []
        applications = []
        leftovers = []
        folders = []
        chosenApp = nil
        selectedLeftovers = []
        selectedFolders = []
        finderTools.stop()
        selectedDownloads = []
        downloads = []
        unavailableFolders = 0
        downloadPreferences.onChange = nil
        downloadPreferences.stop()
        reviewReminder.stop()
    }

    func notchView() -> AnyView { AnyView(UtilitiesNotchView(module: self)) }

    func settingsView() -> AnyView? {
        AnyView(Form {
            FinderToolsSettings(tools: finderTools)
                UtilitiesDownloadSettings(preferences: downloadPreferences)
                Section("File Access") {
                    Text("Cleaner and Uninstaller list only readable items. macOS may require Full Disk Access for some locations.")
                        .foregroundStyle(.secondary)
                    Button("Open Full Disk Access Settings") { Permissions.request(.fullDiskAccess) }
                }
            Section("Cleaner Reminders") {
                UtilitiesReviewReminderPicker(reminder: reviewReminder)
                UtilitiesReviewReminderStatus(reminder: reviewReminder)
            }
        }.formStyle(.grouped))
    }

    func dropZoneView() -> AnyView {
        AnyView(
            Label("Review App for Uninstall", systemImage: "app.dashed")
                .font(.system(size: 12, weight: .semibold))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.radius))
                .onDrop(of: [.fileURL], isTargeted: nil, perform: acceptDrop)
        )
    }

    func quickActions() -> [QuickAction] {
        [
            QuickAction(id: "\(id).quitAll", title: "Quit All Apps", symbol: "power") { [weak self] in self?.quitAll(keepingFrontmost: false) },
            QuickAction(id: "\(id).cleaner", title: "Open Cleaner", symbol: "sparkles") { [weak self] in
                guard let self else { return }
                self.tab = .cleaner
                Notch.open(tab: self.id)
            },
            QuickAction(id: "\(id).downloads", title: "Review Messaging Downloads", symbol: "bubble.left.and.bubble.right",
                        keywords: ["cleaner", "retention", "files"]) { [weak self] in
                guard let self else { return }
                self.cleanerPage = .downloads
                self.tab = .cleaner
                Notch.open(tab: self.id)
            }
        ] + finderTools.quickActions()
    }

    fileprivate func setVisible(_ visible: Bool) {
        self.visible = visible
        if visible { refresh() }
        else {
            scan?.cancel()
            scan = nil
            scanning = false
            confirmation = nil
        }
    }

    fileprivate func refresh(clearMessage: Bool = false) {
        guard active, visible, !working else { return }
        if clearMessage { message = "" }
        scan?.cancel()
        switch tab {
        case .apps:
            refreshRunning()
            scanning = false
        case .ports:
            performScan({ UtilitiesScans.ports() }) { module, result in
                module.ports = result.rows
                if let error = result.error { module.message = error }
            }
        case .uninstall:
            if let chosenApp { scanApp(chosenApp) }
            else {
                performScan({ UtilitiesScans.applications() }) { module, result in
                    module.applications = result.apps
                    if result.unavailable { module.message = "Could not read /Applications." }
                }
            }
        case .cleaner:
            switch cleanerPage {
            case .cache:
                performScan({ UtilitiesScans.cleaner() }) { module, folders in
                    module.folders = folders
                    module.selectedFolders.formIntersection(folders.map(\.url))
                }
            case .downloads:
                let folders = downloadPreferences.folders
                let age = downloadPreferences.ageDays
                performScan({ UtilitiesDownload.scan(folders: folders, olderThan: age) }) { module, result in
                    let old = Dictionary(uniqueKeysWithValues: module.downloads.map { ($0.url, $0) })
                    module.selectedDownloads.formIntersection(result.downloads.compactMap { old[$0.url] == $0 ? $0.url : nil })
                    module.downloads = result.downloads
                    module.unavailableFolders = result.unavailable
                }
            }
        }
    }

    private func downloadPreferencesChanged() {
        selectedDownloads = []
        downloads = []
        unavailableFolders = 0
        if case .trashDownloads = confirmation { confirmation = nil }
        if tab == .cleaner, cleanerPage == .downloads { refresh() }
    }

    fileprivate func reviewSelectedDownloads() {
        guard active, !working, !scanning else { return }
        let selected = downloads.filter { selectedDownloads.contains($0.url) }
        if !selected.isEmpty { confirmation = .trashDownloads(selected) }
    }

    fileprivate func reviewSelectedApps() {
        guard active, !working, !scanning else { return }
        let files = leftovers.filter { selectedLeftovers.contains($0.url) }
        if !files.isEmpty { confirmation = .trashApps(files) }
    }

    fileprivate func reviewSelectedCaches() {
        guard active, !working, !scanning else { return }
        let roots = folders.filter { selectedFolders.contains($0.url) }
        performScan({ UtilitiesScans.cleanerReview(roots) }) { module, files in
            if files.isEmpty { module.message = "No readable cache or log items in the selected folders." }
            else { module.confirmation = .clean(files) }
        }
    }

    private func performScan<Result: Sendable>(_ work: @escaping @Sendable () -> Result,
                                               apply: @escaping @MainActor (UtilitiesModule, Result) -> Void) {
        scan?.cancel()
        scanning = true
        scan = Task.detached(priority: .utility) { [weak self] in
            let result = work()
            guard !Task.isCancelled, let self else { return }
            await MainActor.run {
                guard self.active, self.visible, !Task.isCancelled else { return }
                self.scan = nil
                self.scanning = false
                apply(self, result)
            }
        }
    }

    fileprivate func refreshRunning() {
        guard active else { return }
        running = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isTerminated && $0.processIdentifier != getpid()
        }.sorted { ($0.localizedName ?? "").localizedStandardCompare($1.localizedName ?? "") == .orderedAscending }
    }

    fileprivate func quit(_ apps: [NSRunningApplication], force: Bool) {
        guard active, !working else { return }
        if force, !apps.isEmpty {
            tab = .apps
            confirmation = .forceQuit(apps)
            Notch.open(tab: id)
            return
        }
        requestQuit(apps, force: false)
    }

    private func requestQuit(_ apps: [NSRunningApplication], force: Bool) {
        let accepted = apps.filter { force ? $0.forceTerminate() : $0.terminate() }.count
        message = apps.isEmpty ? "No apps to quit." : "\(force ? "Force quit" : "Quit") requested for \(accepted) of \(apps.count) apps."
        refreshRunning()
    }

    fileprivate func quitAll(keepingFrontmost: Bool) {
        refreshRunning()
        let front = keepingFrontmost ? NSWorkspace.shared.frontmostApplication?.processIdentifier : nil
        if keepingFrontmost, front == nil || front == getpid() {
            message = "Could not identify the frontmost app."
            return
        }
        quit(running.filter { $0.processIdentifier != front }, force: NSEvent.modifierFlags.contains(.option))
    }

    fileprivate func canStop(_ port: UtilitiesPort) -> Bool {
        port.started != nil && port.uid == geteuid() && port.pid > 1 && port.pid != getpid()
    }

    fileprivate func chooseApp(_ url: URL?) {
        guard active, !working else { return }
        chosenApp = url?.standardizedFileURL
        leftovers = []
        selectedLeftovers = []
        confirmation = nil
        message = ""
        if tab != .uninstall { tab = .uninstall }
        else { refresh() }
    }

    private func scanApp(_ url: URL) {
        performScan({ UtilitiesScans.uninstallItems(for: url) }) { module, items in
            module.leftovers = items
            module.selectedLeftovers.formIntersection(items.map(\.url))
            if items.isEmpty { module.message = "This item is not a removable application bundle." }
        }
    }

    fileprivate func acceptDrop(_ providers: [NSItemProvider]) -> Bool {
        guard active, !working, providers.count == 1, let provider = providers.first else { return false }
        let session = reviewSession
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { [weak self] item, _ in
            let url = (item as? URL) ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
            Task { @MainActor in
                guard let self, self.active, self.reviewSession == session, !self.working else { return }
                if let url { self.chooseApp(url) }
                else {
                    self.tab = .uninstall
                    self.message = "Drop an application from Finder."
                }
                Notch.open(tab: self.id)
            }
        }
        return true
    }

    fileprivate func confirm() {
        guard active, let confirmation, !working else { return }
        self.confirmation = nil
        working = true
        scan?.cancel()
        scan = nil
        scanning = false
        let session = reviewSession
        switch confirmation {
        case .stop(let port):
            Task {
                guard reviewSession == session, canStop(port) else { finish("Stop canceled.", from: .ports, session: session); return }
                let listening = await Task.detached(priority: .userInitiated) {
                    UtilitiesScans.ports().rows.contains(port)
                }.value
                guard active, reviewSession == session, listening,
                      let identity = UtilitiesPort.identity(port.pid), identity.start == port.started,
                      identity.uid == geteuid() else {
                    finish("The selected listener has changed.", from: .ports, session: session)
                    return
                }
                let result = Darwin.kill(port.pid, SIGTERM) == 0 ? "Sent quit signal to \(port.process)." :
                    "Could not stop \(port.process): \(String(cString: strerror(errno)))."
                finish(result, from: .ports, session: session)
            }
        case .trashApps(let files), .clean(let files):
            let app = chosenApp
            let source = tab
            Task {
                let unchanged = await Task.detached(priority: .utility) {
                    if source == .uninstall {
                        guard let app, UtilitiesScans.isRemovableApp(app) else { return false }
                    }
                    return files.allSatisfy {
                        UtilitiesScans.isDirectDirectory($0.url.deletingLastPathComponent()) &&
                            $0.identity != nil && UtilitiesFileIdentity($0.url) == $0.identity
                    }
                }.value
                guard unchanged else {
                    finish("The reviewed files changed. Check the refreshed list before moving anything.", from: source, session: session)
                    return
                }
                await recycle(files, from: source, session: session)
            }
        case .trashDownloads(let downloads):
            let folders = Set(downloadPreferences.folders.map(\.path))
            let age = downloadPreferences.ageDays
            Task {
                let reviewedItemsStillMatch = await Task.detached(priority: .utility) {
                    downloads.allSatisfy { folders.contains($0.url.deletingLastPathComponent().path) } &&
                        UtilitiesDownload.stillMatches(downloads, olderThan: age)
                }.value
                guard session == reviewSession else { finish("Review canceled.", from: .cleaner, session: session); return }
                guard reviewedItemsStillMatch, folders == Set(downloadPreferences.folders.map(\.path)),
                      age == downloadPreferences.ageDays else {
                    finish("The files or review settings changed. Review the refreshed list before moving anything.", from: .cleaner, session: session)
                    return
                }
                selectedDownloads = []
                await recycle(downloads.map(\.trashItem), from: .cleaner, session: session)
            }
        case .forceQuit(let apps):
            working = false
            requestQuit(apps, force: true)
        }
    }

    private func recycle(_ files: [UtilitiesFile], from source: UtilitiesTab, session: Int) async {
        guard active, session == reviewSession, !files.isEmpty else {
            finish("No selected items could be moved.", from: source, session: session)
            return
        }
        let (moved, error) = await withCheckedContinuation { continuation in
            NSWorkspace.shared.recycle(files.map(\.url)) { moved, error in
                continuation.resume(returning: (moved, error))
            }
        }
        guard session == reviewSession else { finish("", from: source, session: session); return }
        let movedPaths = Set(moved.keys.map { $0.standardizedFileURL.path })
        let bytes = files.filter { movedPaths.contains($0.url.path) }.reduce(Int64(0)) { $0 + $1.bytes }
        let report = "\(moved.count) of \(files.count) items moved to Trash · \(utilitiesBytes(bytes)) \(source == .cleaner ? "reclaimable" : "moved")"
        if source == .uninstall {
            selectedLeftovers.subtract(moved.keys)
            if let chosenApp, movedPaths.contains(chosenApp.path) {
                self.chosenApp = nil
                leftovers = []
                selectedLeftovers = []
            }
        }
        finish(error.map { "\(report). \($0.localizedDescription)" } ?? report, from: source, session: session)
    }

    private func finish(_ result: String, from source: UtilitiesTab, session: Int) {
        working = false
        guard active else { return }
        if tab == source, reviewSession == session { message = result }
        refresh()
    }
}

private func utilitiesBytes(_ bytes: Int64) -> String {
    BNFormat.bytes(bytes)
}

private struct UtilitiesNotchView: View {
    @ObservedObject var module: UtilitiesModule

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 6) {
                NotchHeader("Utilities", subtitle: module.scanning ? "Scanning…" : module.working ? "Working…" : nil, chip: {
                    HStack(spacing: 4) {
                        ForEach(UtilitiesTab.allCases) { tab in
                            NotchChip(tab.rawValue, selected: module.tab == tab) { module.tab = tab }
                        }
                    }
                }, trailing: {
                    NotchIconButton(symbol: "arrow.clockwise", size: 22, help: "Refresh") { module.refresh(clearMessage: true) }
                        .disabled(module.scanning || module.working)
                })
                if let confirmation = module.confirmation {
                    VStack(spacing: 10) {
                        Text(confirmation.title).fontWeight(.semibold)
                        if let details = confirmation.details {
                            Text(details).lineLimit(2).foregroundStyle(Theme.secondary).notchHelp(details)
                        }
                        HStack {
                            Button("Cancel") { module.confirmation = nil }
                            Button(confirmation.button, role: .destructive) { module.confirm() }
                                .buttonStyle(.bordered)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    switch module.tab {
                    case .apps: apps
                    case .ports: ports
                    case .uninstall: uninstall
                    case .cleaner: cleaner
                    }
                }
                if module.scanning || module.working || !module.message.isEmpty {
                    Text(module.working ? "Working…" : module.scanning ? "Scanning…" : module.message)
                        .foregroundStyle(Theme.secondary)
                        .lineLimit(1)
                        .notchHelp(module.message)
                }
            }
            .font(.system(size: 11))
            .controlSize(.small)
        }
        .padding(.horizontal, 4)
        .onAppear { module.setVisible(true) }
        .onDisappear { module.setVisible(false) }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)) { _ in
            if module.tab == .apps { module.refreshRunning() }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)) { _ in
            if module.tab == .apps { module.refreshRunning() }
        }
    }

    private var apps: some View {
        VStack(spacing: 5) {
            rows(module.running, id: \.processIdentifier, empty: "No other regular apps are running.") { app in
                HStack {
                    if let icon = app.icon { Image(nsImage: icon).resizable().frame(width: 19, height: 19) }
                     Text(app.localizedName ?? "Process \(app.processIdentifier)").lineLimit(1)
                        .notchHelp(app.localizedName ?? "Process \(app.processIdentifier)")
                    Spacer()
                    Button("Quit") { module.quit([app], force: NSEvent.modifierFlags.contains(.option)) }
                        .notchHelp("Hold Option to force quit.")
                }
            }
            HStack {
                Text("Hold ⌥ to force quit").foregroundStyle(Theme.secondary)
                Spacer()
                Button("Quit Others") { module.quitAll(keepingFrontmost: true) }
                    .notchHelp("Quit all apps except the frontmost app.")
                Button("Quit All") { module.quitAll(keepingFrontmost: false) }
            }
        }
    }

    private var ports: some View {
        rows(module.ports, id: \.id, empty: "No TCP listeners found.") { port in
            HStack {
                Text(port.process).lineLimit(1).notchHelp(port.process)
                Spacer()
                Text("PID \(port.pid)").foregroundStyle(Theme.secondary).monospacedDigit()
                Text(":\(port.port)").monospacedDigit().frame(width: 56, alignment: .trailing)
                Button("Stop") { module.confirmation = .stop(port) }
                    .disabled(!module.canStop(port) || module.working || module.scanning)
                    .accessibilityLabel("Stop \(port.process) on port \(port.port)")
            }
        }
    }

    private var uninstall: some View {
        VStack(spacing: 5) {
            if module.chosenApp == nil {
                Text("Drop an app here or choose one from /Applications.")
                    .foregroundStyle(Theme.secondary)
                rows(module.applications, id: \.id, empty: "No removable apps found.") { app in
                    Button { module.chooseApp(app.url) } label: {
                        HStack {
                            Text(app.name).lineLimit(1).notchHelp(app.url.path)
                            Spacer()
                            Text(utilitiesBytes(app.bytes)).monospacedDigit().foregroundStyle(Theme.secondary)
                            Image(systemName: "chevron.right").foregroundStyle(Theme.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(module.working)
                }
            } else {
                HStack {
                    Button("All Apps") { module.chooseApp(nil) }.disabled(module.working)
                    Spacer()
                    Text("Select the app and any related files to remove.").foregroundStyle(Theme.secondary)
                }
                fileRows(module.leftovers, selection: $module.selectedLeftovers, empty: "No removable items.")
                HStack {
                    SelectAllButton(label: "Select All", urls: module.leftovers.map(\.url), selection: $module.selectedLeftovers)
                    Spacer()
                    Button("Move to Trash…") { module.reviewSelectedApps() }
                        .disabled(module.selectedLeftovers.isEmpty)
                }
                .disabled(module.scanning || module.working)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: nil, perform: module.acceptDrop)
    }

    private var cleaner: some View {
        VStack(spacing: 6) {
            HStack {
                HStack(spacing: 4) {
                    ForEach(UtilitiesCleanerPage.allCases, id: \.self) { page in
                        NotchChip(page.rawValue, selected: module.cleanerPage == page) { module.cleanerPage = page }
                    }
                }
                .disabled(module.working)
                Spacer()
                UtilitiesReviewReminderPicker(reminder: module.reviewReminder)
                    .frame(maxWidth: 225)
            }
            switch module.cleanerPage {
            case .cache: cacheCleaner
            case .downloads: downloadCleaner
            }
        }
    }

    private var cacheCleaner: some View {
        VStack(spacing: 5) {
            fileRows(module.folders, selection: $module.selectedFolders, empty: "No cache folders found.")
            HStack {
                Text("Empty Trash to reclaim disk space.").foregroundStyle(Theme.secondary)
                Spacer()
                Button("Clean Selected…") { module.reviewSelectedCaches() }
                    .disabled(module.selectedFolders.isEmpty)
            }
            .disabled(module.scanning || module.working)
        }
    }

    private var downloadCleaner: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                UtilitiesDownloadCaption(preferences: module.downloadPreferences, unavailable: module.unavailableFolders)
                Spacer()
                Button("Add Folders…") { module.downloadPreferences.addFolders() }
                    .disabled(module.working)
            }
            rows(module.downloads, id: \.id, empty: "No eligible files found in the selected folders.") { item in
                HStack {
                    Toggle(isOn: selected(item.url, in: $module.selectedDownloads)) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                            Text(item.url.deletingLastPathComponent().lastPathComponent)
                                .lineLimit(1).foregroundStyle(Theme.secondary)
                        }
                        .notchHelp(item.url.path)
                    }
                    .toggleStyle(.checkbox)
                    .disabled(module.scanning || module.working)
                    Spacer()
                    Text(item.activity.bnFormatted(date: .abbreviated, time: .omitted))
                        .foregroundStyle(Theme.secondary)
                    Text(utilitiesBytes(item.bytes)).monospacedDigit().foregroundStyle(Theme.secondary)
                    NotchIconButton(symbol: "folder", help: "Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([item.url])
                    }
                    .accessibilityLabel("Show \(item.url.lastPathComponent) in Finder")
                }
            }
            HStack {
                Text("\(module.selectedDownloads.count) selected").foregroundStyle(Theme.secondary)
                Spacer()
                Button("Move Selected to Trash…") { module.reviewSelectedDownloads() }
                    .disabled(module.selectedDownloads.isEmpty || module.scanning || module.working)
            }
        }
    }

    private func selected(_ url: URL, in selection: Binding<Set<URL>>) -> Binding<Bool> {
        Binding(get: { selection.wrappedValue.contains(url) }, set: { selected in
            if selected { selection.wrappedValue.insert(url) }
            else { selection.wrappedValue.remove(url) }
        })
    }

    private func fileRows(_ items: [UtilitiesFile], selection: Binding<Set<URL>>, empty: String) -> some View {
        rows(items, id: \.id, empty: empty) { file in
            HStack {
                Toggle(isOn: selected(file.url, in: selection)) {
                    Text(file.name).lineLimit(1).truncationMode(.middle).notchHelp(file.url.path)
                }
                .toggleStyle(.checkbox)
                .disabled(module.scanning || module.working)
                Spacer()
                Text(utilitiesBytes(file.bytes)).monospacedDigit().foregroundStyle(Theme.secondary)
            }
        }
    }

    private func rows<Item, ID: Hashable, Row: View>(_ items: [Item], id: KeyPath<Item, ID>, empty: String,
                                                    @ViewBuilder row: @escaping (Item) -> Row) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 5) {
                if items.isEmpty && !module.scanning { Text(empty).foregroundStyle(Theme.secondary) }
                ForEach(items, id: id) { item in NotchRow { row(item).frame(minHeight: 20) } }
            }
            .padding(.trailing, 10)
        }
        .frame(maxHeight: .infinity)
    }
}

private struct UtilitiesDownloadCaption: View {
    @ObservedObject var preferences: UtilitiesDownloadPreferences
    let unavailable: Int

    var body: some View {
        let folders = preferences.folders.count
        let note = unavailable > 0 ? " · \(unavailable) unavailable" : ""
        Text(preferences.pickerMessage.isEmpty
             ? "\(folders) folder\(folders == 1 ? "" : "s") · \(preferences.ageDays)+ days old\(note)"
             : preferences.pickerMessage)
            .foregroundStyle(Theme.secondary)
            .lineLimit(1)
    }
}

private struct SelectAllButton: View {
    let label: String
    let urls: [URL]
    @Binding var selection: Set<URL>

    var body: some View {
        let allSelected = selection.count == urls.count
        Button(allSelected ? "Clear Selection" : label) {
            selection = allSelected ? [] : Set(urls)
        }
        .disabled(urls.isEmpty)
    }
}
