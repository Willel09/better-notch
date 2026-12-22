import Combine
import AppKit
import CoreGraphics
import SwiftUI

private enum ScreenTimeCategory: String, CaseIterable, Identifiable {
    case dev, browser, social, communication, productivity, entertainment, other
    var id: String { rawValue }
    var title: String { self == .dev ? "Development" : rawValue.capitalized }
    var color: Color {
        switch self {
        case .dev: .purple
        case .browser: .blue
        case .social: .pink
        case .communication: .cyan
        case .productivity: .green
        case .entertainment: .orange
        case .other: .gray
        }
    }

    static let defaults: [String: Self] = [
        "com.apple.dt.Xcode": .dev, "com.microsoft.VSCode": .dev, "com.apple.Terminal": .dev,
        "com.googlecode.iterm2": .dev, "com.jetbrains.intellij": .dev, "com.todesktop.230313mzl4w4u92": .dev,
        "com.apple.Safari": .browser, "com.google.Chrome": .browser, "org.mozilla.firefox": .browser,
        "com.microsoft.edgemac": .browser, "com.brave.Browser": .browser, "company.thebrowser.Browser": .browser,
        "com.atebits.Tweetie2": .social, "com.facebook.Facebook": .social, "com.reddit.Reddit": .social,
        "com.apple.mail": .communication, "com.apple.MobileSMS": .communication, "com.hnc.Discord": .communication,
        "com.tinyspeck.slackmacgap": .communication, "com.microsoft.teams2": .communication, "us.zoom.xos": .communication,
        "com.apple.iWork.Pages": .productivity, "com.apple.Notes": .productivity, "com.apple.FinalCut": .productivity,
        "com.microsoft.Word": .productivity, "com.microsoft.Excel": .productivity, "notion.id": .productivity,
        "com.apple.Music": .entertainment, "com.apple.TV": .entertainment, "com.spotify.client": .entertainment,
        "org.videolan.vlc": .entertainment, "com.valvesoftware.steam": .entertainment
    ]

    /// Bundle-ID fragments for apps that aren't listed explicitly (IDEs, terminals, AI coding tools…).
    private static let hints: [(Self, [String])] = [
        (.dev, ["opencode", "xcode", "vscode", "visualstudio", "jetbrains", "intellij", "pycharm", "webstorm", "goland",
                "rubymine", "clion", "rider", "android.studio", "sublimetext", "sublimehq", "nova", "zed", "cursor",
                "todesktop", "windsurf", "codeium", "claude.code", "anthropic.claude", "openai.codex", "codex",
                "terminal", "iterm", "ghostty", "wezterm", "alacritty", "kitty", "warp", "hyper", "tmux",
                "github", "gitkraken", "sourcetree", "tower", "fork", "postman", "insomnia", "docker", "tableplus",
                "sequel", "simulator", "instruments", "proxyman", "charles", "filemerge", "textmate", "bbedit",
                "macvim", "vim", "emacs", "jupyter", "kiro", "trae", "antigravity"]),
        (.browser, ["safari", "chrome", "firefox", "edgemac", "brave", "thebrowser", "opera", "vivaldi", "arc", "orion"]),
        (.communication, ["slack", "discord", "zoom", "teams", "whatsapp", "telegram", "signal", "messages", "mobilesms",
                          "facetime", "skype", "mail", "outlook", "spark", "airmail", "beeper"]),
        (.social, ["twitter", "tweetie", "facebook", "reddit", "instagram", "tiktok", "linkedin", "mastodon", "ivory"]),
        (.entertainment, ["spotify", "music", "netflix", "vlc", "plex", "steam", "youtube", "twitch", "podcasts", "tv"]),
        (.productivity, ["notion", "obsidian", "notes", "pages", "numbers", "keynote", "word", "excel", "powerpoint",
                         "reminders", "calendar", "things", "todoist", "bear", "figma", "sketch", "finalcut", "linear",
                         "preview", "pdf", "onenote", "craft", "evernote"])
    ]

    static func guess(_ bundleID: String) -> Self {
        if let known = defaults[bundleID] { return known }
        let id = bundleID.lowercased()
        let parts = Set(id.split(separator: ".").map(String.init))
        for (category, words) in hints {
            for word in words where parts.contains(word) || (word.count > 4 && id.contains(word)) { return category }
        }
        return .other
    }
}

private struct ScreenTimeDay: Codable, Equatable {
    var apps: [String: TimeInterval] = [:]
    var switches = 0
    var total: TimeInterval { apps.values.reduce(0, +) }

    static func activeWindow(from previous: Date, until now: Date, idle: TimeInterval, priorIdle: TimeInterval?) -> Range<Date>? {
        guard idle.isFinite, idle >= 0 else { return nil }
        // Bound delayed callbacks; never credit time after the idle cutoff.
        var start = max(previous, now.addingTimeInterval(-10))
        if idle <= 120, let priorIdle, priorIdle > 120 {
            start = max(start, now.addingTimeInterval(-idle))
        }
        let end = now.addingTimeInterval(-max(0, idle - 120))
        return end > start ? start..<end : nil
    }
}

private enum ScreenTimePeriod: String, CaseIterable, Identifiable {
    case today = "Today", yesterday = "Yesterday", week = "7-day total"
    var id: String { rawValue }
    var offsets: Range<Int> {
        switch self {
        case .today: 0..<1
        case .yesterday: 1..<2
        case .week: 0..<7
        }
    }
}

private enum ScreenTimeStore {
    static let queue = DispatchQueue(label: "app.betternotch.screentime", qos: .utility)
    static var cutoffKey: String {
        let calendar = Calendar(identifier: .gregorian)
        let today = calendar.startOfDay(for: .now)
        return key(for: calendar.date(byAdding: .day, value: -365, to: today) ?? today, calendar: calendar)
    }
    static var directory: URL {
        URL.applicationSupportDirectory.appending(path: "BetterNotch/screentime", directoryHint: .isDirectory)
    }

    static func key(for date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    static func load() throws -> [String: ScreenTimeDay] {
        let files = FileManager.default
        guard files.fileExists(atPath: directory.path) else { return [:] }
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        let decoder = JSONDecoder()
        let cutoff = cutoffKey
        var days: [String: ScreenTimeDay] = [:]
        var legacy: [String: ScreenTimeDay] = [:]
        var readError: Error?
        let urls = files.enumerator(at: directory, includingPropertiesForKeys: nil, errorHandler: { _, error in
            readError = error
            return false
        })
        guard let urls else {
            if let readError { throw readError }
            return [:]
        }
        for case let file as URL in urls {
            guard file.pathExtension == "json" else { continue }
            let name = file.deletingPathExtension().lastPathComponent
            if name.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil {
                guard name >= cutoff else { continue }
                let day = try decoder.decode(ScreenTimeDay.self, from: Data(contentsOf: file))
                days[name] = ScreenTimeDay(apps: day.apps.filter { (0...172_800).contains($0.value) },
                                           switches: min(1_000_000, max(0, day.switches)))
            } else {
                // Older versions used a localized filename, including nested paths in slash locales.
                let relative = String(file.deletingPathExtension().path.dropFirst(directory.path.count + 1))
                if let date = formatter.date(from: relative) {
                    let key = key(for: date, calendar: Calendar(identifier: .gregorian))
                    if key >= cutoff {
                        let apps = try decoder.decode([String: TimeInterval].self, from: Data(contentsOf: file))
                        legacy[key] = ScreenTimeDay(apps: apps.filter { (0...172_800).contains($0.value) })
                    }
                }
            }
        }
        if let readError { throw readError }
        return days.merging(legacy) { current, _ in current }
    }

    static func save(_ days: [String: ScreenTimeDay], pruneBefore cutoff: String?) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        for (key, day) in days {
            let url = directory.appending(path: "\(key).json")
            try encoder.encode(day).write(to: url, options: .atomic)
        }
        if let cutoff {
            for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                let name = url.deletingPathExtension().lastPathComponent
                if url.pathExtension == "json", name < cutoff,
                   name.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil {
                    try FileManager.default.removeItem(at: url)
                }
            }
        }
    }

    static func reset() throws {
        do {
            try FileManager.default.removeItem(at: directory)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            return
        }
    }
}

@MainActor
final class ScreenTimeModule: NotchModule, ObservableObject {
    let id = "screentime", title = "Screen Time", symbol = "hourglass", category = ModuleCategory.productivity
    let summary = "See where your time goes by app and category. Data stays on your Mac."
    let hasNotchTab = true
    /// header 24 + categories column (label + 7 rows ≈ 132) + padding; +24 when a storage error row shows.
    var preferredHeight: CGFloat { 180 + (storageError == nil ? 0 : 24) }

    @AppStorage(prefKey("screentime", "excluded")) fileprivate var excluded = "" {
        didSet {
            resetSample()
            objectWillChange.send()
        }
    }
    @AppStorage(prefKey("screentime", "dayStart")) fileprivate var dayStart = 0 {
        didSet { refreshDay() }
    }
    @AppStorage(prefKey("screentime", "mapping")) private var mapping = ""
    @Published private var days: [String: ScreenTimeDay] = [:]
    @Published private var currentDay = ""
    @Published fileprivate var storageError: String?
    @Published fileprivate private(set) var resetting = false
    @Published fileprivate private(set) var loaded = false
    @Published fileprivate private(set) var loading = false
    private var running = false
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var currentApp: String?
    private var lastSample = Date()
    private var lastUptime = ProcessInfo.processInfo.systemUptime
    private var lastIdleSeconds: TimeInterval?
    private var dirty: Set<String> = []
    private var saveWork: DispatchWorkItem?
    private var revision = 0
    private var prunedBefore: String?
    private var suspendedBy: Set<Notification.Name> = []
    private var locked = false
    @Published private var appInfo: [String: (name: String, icon: NSImage?)] = [:]
    private var loadingAppInfo: Set<String> = []

    private var calendar: Calendar { Calendar(identifier: .gregorian) }
    private var isSuspended: Bool { locked || !suspendedBy.isEmpty }

    var tabIsEmpty: Bool { loaded && storageError == nil && days.values.allSatisfy { $0.total == 0 } }
    private var tabWatch: AnyCancellable?

    private var heightWatch: AnyCancellable?

    func start() {
        tabWatch = NotchTabEmptyWatch.make(moduleID: "screentime", isEmpty: { [weak self] in self?.tabIsEmpty ?? false }, publishers: [objectWillChange.map { _ in () }.eraseToAnyPublisher()])
        heightWatch = NotchHeightWatch.make(moduleID: "screentime", height: { [weak self] in self?.preferredHeight ?? 180 }, publishers: [objectWillChange.map { _ in () }.eraseToAnyPublisher()])
        guard !running else { return }
        running = true
        refreshDay()
        locked = (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
        let distributed = DistributedNotificationCenter.default()
        distributed.addObserver(self, selector: #selector(lock(_:)), name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        distributed.addObserver(self, selector: #selector(unlock(_:)), name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
        load()
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                             object: nil, queue: .main) { [weak self] notification in
            MainActor.assumeIsolated {
                let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                self?.sample(nextApp: app?.bundleIdentifier)
            }
        })
        for (suspend, resume) in [(NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification),
                                  (NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification),
                                  (NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification)] {
            observers.append(center.addObserver(forName: suspend, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.sample(nextApp: self?.currentApp)
                    self?.suspendedBy.insert(suspend)
                    self?.pauseTracking()
                }
            })
            observers.append(center.addObserver(forName: resume, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.suspendedBy.remove(suspend)
                    self?.resumeTracking()
                }
            })
        }
        resumeTracking()
    }

    private func pauseTracking() {
        timer?.invalidate()
        timer = nil
        flush()
    }

    private func resumeTracking() {
        guard running, loaded, !isSuspended, !resetting, timer == nil else { return }
        refreshDay()
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.sample(nextApp: Self.regularFrontmost())
            }
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    @objc private func lock(_ notification: Notification) {
        sample(nextApp: currentApp)
        locked = true
        pauseTracking()
    }

    @objc private func unlock(_ notification: Notification) {
        locked = false
        resumeTracking()
    }

    func stop() {
        tabWatch = nil
        heightWatch = nil
        if timer != nil { sample(nextApp: currentApp) }
        running = false
        pauseTracking()
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        observers.removeAll()
        DistributedNotificationCenter.default().removeObserver(self)
        locked = false
        suspendedBy.removeAll()
    }

    private func day(for date: Date) -> Date {
        let midnight = calendar.startOfDay(for: date)
        return date < boundary(for: midnight)
            ? (calendar.date(byAdding: .day, value: -1, to: midnight) ?? midnight) : midnight
    }

    private func boundary(for midnight: Date) -> Date {
        calendar.date(bySettingHour: min(23, max(0, dayStart)), minute: 0, second: 0, of: midnight) ?? midnight
    }

    private func refreshDay() {
        resetSample()
        currentDay = ScreenTimeStore.key(for: day(for: lastSample), calendar: calendar)
    }

    private static func regularFrontmost() -> String? {
        guard let app = NSWorkspace.shared.frontmostApplication, app.activationPolicy == .regular else { return nil }
        return app.bundleIdentifier
    }

    /// Bundle IDs of running background agents / accessory apps (also hides ones recorded by older versions).
    fileprivate static func backgroundIDs() -> Set<String> {
        Set(NSWorkspace.shared.runningApplications.filter { $0.activationPolicy != .regular }.compactMap(\.bundleIdentifier))
    }

    private func resetSample() {
        lastSample = .now
        lastUptime = ProcessInfo.processInfo.systemUptime
        lastIdleSeconds = nil
        currentApp = Self.regularFrontmost()
    }

    private func sample(nextApp: String?) {
        guard running, loaded, !isSuspended, !resetting else { return }
        let now = Date()
        let uptime = ProcessInfo.processInfo.systemUptime
        let previous = lastSample
        let awake = uptime - lastUptime
        let app = currentApp
        lastSample = now
        lastUptime = uptime
        currentApp = nextApp
        let today = ScreenTimeStore.key(for: day(for: now), calendar: calendar)
        if today != currentDay { currentDay = today }
        let elapsed = now.timeIntervalSince(previous)
        guard elapsed >= 0, abs(elapsed - awake) < 2 else {
            lastIdleSeconds = nil
            return
        }
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        let priorIdle = lastIdleSeconds
        lastIdleSeconds = idle
        let excluded = excludedIDs
        var updated = days
        var changed: Set<String> = []
        if let app, !excluded.contains(app),
           let active = ScreenTimeDay.activeWindow(from: previous, until: now, idle: idle, priorIdle: priorIdle) {
            var start = active.lowerBound
            let activeUntil = active.upperBound
            while start < activeUntil {
                let date = day(for: start)
                let key = ScreenTimeStore.key(for: date, calendar: calendar)
                let nextDay = calendar.date(byAdding: .day, value: 1, to: date) ?? now
                let end = min(activeUntil, boundary(for: nextDay))
                guard end > start else { break }
                updated[key, default: ScreenTimeDay()].apps[app, default: 0] += end.timeIntervalSince(start)
                changed.insert(key)
                start = end
            }
        }
        if let app, let nextApp, nextApp != app, (0...120).contains(idle),
           !excluded.contains(app), !excluded.contains(nextApp) {
            updated[today, default: ScreenTimeDay()].switches += 1
            changed.insert(today)
        }
        guard !changed.isEmpty else { return }
        days = updated
        dirty.formUnion(changed)
        scheduleSave()
    }

    fileprivate func load() {
        guard !loaded, !loading, !resetting else { return }
        loading = true
        ScreenTimeStore.queue.async { [weak self] in
            let result = Result { try ScreenTimeStore.load() }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.loading = false
                guard !self.resetting else { return }
                switch result {
                case .success(let days):
                    self.days = days
                    self.loaded = true
                    self.storageError = nil
                    self.resumeTracking()
                case .failure:
                    self.storageError = "Couldn’t read Screen Time history."
                }
            }
        }
    }

    private func scheduleSave() {
        guard saveWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in self?.flush() }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: work)
    }

    private func flush() {
        saveWork?.cancel()
        saveWork = nil
        guard !dirty.isEmpty else { return }
        let snapshot = days.filter { dirty.contains($0.key) }
        let revision = revision
        let cutoff = ScreenTimeStore.cutoffKey
        let pruneBefore = prunedBefore == cutoff ? nil : cutoff
        if pruneBefore != nil { days = days.filter { $0.key >= cutoff } }
        dirty.removeAll()
        ScreenTimeStore.queue.async { [weak self] in
            let result = Result { try ScreenTimeStore.save(snapshot, pruneBefore: pruneBefore) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.revision == revision else { return }
                switch result {
                case .success:
                    self.prunedBefore = cutoff
                    self.storageError = nil
                case .failure:
                    self.storageError = "Couldn’t save Screen Time history."
                    self.dirty.formUnion(snapshot.keys)
                    if self.running && !self.isSuspended { self.scheduleSave() }
                }
            }
        }
    }

    fileprivate func reset() {
        guard !resetting else { return }
        resetting = true
        timer?.invalidate()
        timer = nil
        revision += 1
        saveWork?.cancel()
        saveWork = nil
        ScreenTimeStore.queue.async { [weak self] in
            let result = Result { try ScreenTimeStore.reset() }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.resetting = false
                switch result {
                case .success:
                    self.days = [:]
                    self.dirty.removeAll()
                    self.loaded = true
                    self.storageError = nil
                    self.prunedBefore = nil
                case .failure:
                    self.storageError = "Couldn’t reset Screen Time history."
                    if self.loaded {
                        self.dirty.formUnion(self.days.keys)
                        if self.running { self.scheduleSave() }
                    } else if self.running {
                        self.load()
                    }
                }
                self.resumeTracking()
            }
        }
    }

    fileprivate var excludedIDs: Set<String> {
        Set(excluded.split { $0 == "," || $0.isNewline }
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
    }

    private var overrides: [String: ScreenTimeCategory] {
        var values: [String: ScreenTimeCategory] = [:]
        for line in mapping.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1)
            if parts.count == 2, let category = ScreenTimeCategory(rawValue: String(parts[1])) {
                values[String(parts[0])] = category
            }
        }
        return values
    }

    fileprivate var knownApps: [String] {
        Set(days.values.flatMap { $0.apps.keys }).union(excludedIDs).union(overrides.keys).sorted()
    }

    fileprivate func category(for app: String) -> ScreenTimeCategory {
        overrides[app] ?? ScreenTimeCategory.guess(app)
    }

    fileprivate func setCategory(_ category: ScreenTimeCategory, for app: String) {
        var values = overrides
        values[app] = category
        mapping = values.keys.sorted().compactMap { key in values[key].map { "\(key)=\($0.rawValue)" } }.joined(separator: "\n")
        objectWillChange.send()
    }

    fileprivate func info(for app: String) -> (name: String, icon: NSImage?) {
        if let info = appInfo[app] { return info }
        if loadingAppInfo.insert(app).inserted {
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app)
                let name = url?.deletingPathExtension().lastPathComponent ?? app
                let icon = url.map { NSWorkspace.shared.icon(forFile: $0.path) }
                DispatchQueue.main.async { [weak self] in
                    self?.loadingAppInfo.remove(app)
                    self?.appInfo[app] = (name, icon)
                }
            }
        }
        return (app, nil)
    }

    fileprivate func report(for period: ScreenTimePeriod) -> ScreenTimeDay {
        let today = day(for: .now)
        var combined = ScreenTimeDay()
        let hidden = Self.backgroundIDs()
        for offset in period.offsets {
            guard let date = calendar.date(byAdding: .day, value: -offset, to: today),
                  let day = days[ScreenTimeStore.key(for: date, calendar: calendar)] else { continue }
            combined.apps.merge(day.apps, uniquingKeysWith: +)
            combined.switches += day.switches
        }
        combined.apps = combined.apps.filter { !hidden.contains($0.key) && !$0.key.hasSuffix("Agent") }
        return combined
    }

    fileprivate func categories(in report: ScreenTimeDay) -> [ScreenTimeCategory: TimeInterval] {
        let custom = overrides
        return report.apps.reduce(into: [:]) { totals, entry in
            totals[custom[entry.key] ?? ScreenTimeCategory.guess(entry.key), default: 0] += entry.value
        }
    }

    func notchView() -> AnyView { AnyView(ScreenTimePane(module: self).notchStyle()) }
    func widgetView() -> AnyView? { AnyView(ScreenTimeWidget(module: self).notchStyle()) }
    func settingsView() -> AnyView? { AnyView(ScreenTimeSettings(module: self)) }
}

private func screenTimeDuration(_ duration: TimeInterval) -> String {
    let seconds = Int(max(0, duration))
    if seconds >= 3600 { return "\(seconds / 3600)h \(seconds / 60 % 60)m" }
    if seconds >= 60 { return "\(seconds / 60)m" }
    return "\(seconds)s"
}

private struct ScreenTimeDonut: View {
    let values: [ScreenTimeCategory: TimeInterval]
    let size: CGFloat
    let thickness: CGFloat

    var body: some View {
        let total = values.values.reduce(0, +)
        Canvas { context, canvas in
            let center = CGPoint(x: canvas.width / 2, y: canvas.height / 2)
            let radius = (min(canvas.width, canvas.height) - thickness) / 2
            let track = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
            context.stroke(Path(ellipseIn: track), with: .color(Theme.cardHover), lineWidth: thickness)
            guard total > 0 else { return }
            let segments = ScreenTimeCategory.allCases.filter { values[$0, default: 0] > 0 }
            var angle = -90.0
            for category in segments {
                let span = 360 * values[category, default: 0] / total
                let gap = segments.count > 1 ? min(2, span * 0.18) : 0
                var path = Path()
                if segments.count == 1 {
                    path.addEllipse(in: track)
                } else {
                    path.addArc(center: center, radius: radius, startAngle: .degrees(angle + gap / 2),
                                endAngle: .degrees(angle + span - gap / 2), clockwise: false)
                }
                context.stroke(path, with: .color(category.color), lineWidth: thickness)
                angle += span
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

private struct ScreenTimePane: View {
    @ObservedObject var module: ScreenTimeModule
    @State private var period = ScreenTimePeriod.today

    var body: some View {
        let report = module.report(for: period)
        let categories = module.categories(in: report)
        let apps = report.apps.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
        VStack(spacing: 6) {
            NotchHeader("Screen Time", subtitle: "\(screenTimeDuration(report.total)) · \(report.switches) app switches") {
                EmptyView()
            } trailing: {
                ForEach(ScreenTimePeriod.allCases) { p in
                    NotchChip(p.rawValue, selected: period == p) { period = p }
                }
            }
            HStack(spacing: 0) {
                ZStack {
                    ScreenTimeDonut(values: categories, size: 104, thickness: 10)
                    Text(screenTimeDuration(report.total)).font(.system(size: 16, weight: .bold)).monospacedDigit()
                        .accessibilityLabel("Recorded use: \(screenTimeDuration(report.total))")
                }
                .padding(.trailing, 14)
                NotchVDivider()
                VStack(alignment: .leading, spacing: 4) {
                    NotchLabel(text: "Categories")
                    ForEach(ScreenTimeCategory.allCases) { category in
                        HStack(spacing: 5) {
                            Circle().fill(category.color).frame(width: 6, height: 6).accessibilityHidden(true)
                            Text(category.title)
                            Spacer(minLength: 3)
                            Text(screenTimeDuration(categories[category, default: 0]))
                                .monospacedDigit().foregroundStyle(Theme.secondary)
                        }
                    }
                }
                .frame(minWidth: 130, maxWidth: 170)
                .padding(.horizontal, 12)
                NotchVDivider()
                VStack(alignment: .leading, spacing: 4) {
                    NotchLabel(text: "Top apps")
                    if apps.isEmpty {
                        Text(emptyMessage).foregroundStyle(Theme.secondary)
                            .frame(maxHeight: .infinity, alignment: .center)
                    }
                    ForEach(apps.prefix(5), id: \.key) { app, time in
                        let info = module.info(for: app)
                        let tint = module.category(for: app).color
                        HStack(spacing: 6) {
                            Group {
                                if let icon = info.icon { Image(nsImage: icon).resizable() }
                                else { Image(systemName: "app") }
                            }
                            .frame(width: 14, height: 14).accessibilityHidden(true)
                            Text(info.name).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                                .notchHelp(info.name)
                            NotchBar(value: time / max(apps.first?.value ?? 0, 0.001), tint: tint)
                                .frame(width: 50).accessibilityHidden(true)
                            Text(screenTimeDuration(time)).monospacedDigit().foregroundStyle(Theme.secondary)
                                .frame(width: 52, alignment: .trailing)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 12)
            }
            if let error = module.storageError {
                HStack {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(Theme.orange).lineLimit(1).notchHelp(error)
                    if !module.loaded { NotchPillButton(title: "Retry", prominent: false) { module.load() }.disabled(module.loading) }
                }
            }
        }
        .font(.system(size: 11))
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
    }

    private var emptyMessage: String {
        if module.resetting { return "Deleting history…" }
        if module.loading { return "Loading history…" }
        if !module.loaded { return "History unavailable" }
        return "No activity for this period"
    }
}

private struct ScreenTimeWidget: View {
    @ObservedObject var module: ScreenTimeModule
    @Environment(\.dashboardTitlesWidget) private var titled

    var body: some View {
        let report = module.report(for: .today)
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 7) {
                ScreenTimeDonut(values: module.categories(in: report), size: 34, thickness: 4)
                totals(report)
            }
            .fixedSize(horizontal: true, vertical: false)
            VStack(spacing: 4) {
                ScreenTimeDonut(values: module.categories(in: report), size: 28, thickness: 4)
                totals(report)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }

    private func totals(_ report: ScreenTimeDay) -> some View {
        let value = module.loaded ? screenTimeDuration(report.total) : "—"
        return VStack(spacing: 3) {
            if !titled { Text("Screen Time").font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.secondary) }
            Text(value).font(.system(size: 13, weight: .semibold)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.75)
                .notchHelp(module.loaded ? "Today: \(value)" : module.loading ? "Loading" : "History unavailable")
        }
    }
}

private struct ScreenTimeSettings: View {
    @ObservedObject var module: ScreenTimeModule
    @State private var confirmReset = false

    var body: some View {
        Form {
            Section("Tracking") {
                Stepper(String(format: "Day starts at %02d:00", module.dayStart), value: $module.dayStart, in: 0...23)
                TextField("Excluded app bundle IDs", text: $module.excluded, axis: .vertical)
                Text("Only the foreground app is tracked. Tracking pauses when the Mac locks or sleeps, and after two minutes without input. Separate excluded bundle IDs with commas or new lines; exclusions apply to future activity and switches.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("App categories") {
                if module.knownApps.isEmpty {
                    Text("Apps appear here after Screen Time records them.").foregroundStyle(.secondary)
                }
                ForEach(module.knownApps, id: \.self) { app in
                    Picker(selection: Binding(get: { module.category(for: app) },
                                              set: { module.setCategory($0, for: app) })) {
                        ForEach(ScreenTimeCategory.allCases) { Text($0.title).tag($0) }
                    } label: {
                        VStack(alignment: .leading) {
                            let name = module.info(for: app).name
                            Text(name).lineLimit(1).notchHelp(name)
                            Text(app).font(.caption).foregroundStyle(.secondary).lineLimit(1).notchHelp(app)
                        }
                    }
                }
            }
            Section("History") {
                Text("Recent history covers up to 366 days. Changing the day start applies to new activity.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Reset Screen Time history…", role: .destructive) { confirmReset = true }
                    .disabled(module.resetting)
                if let error = module.storageError { Text(error).foregroundStyle(.orange) }
                if !module.loaded, module.storageError != nil {
                    Button("Retry loading history") { module.load() }.disabled(module.loading || module.resetting)
                }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Delete all recorded Screen Time history?", isPresented: $confirmReset) {
            Button("Delete History", role: .destructive) { module.reset() }
        }
    }
}
