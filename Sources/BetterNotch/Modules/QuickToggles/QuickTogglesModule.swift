import AppKit
import Combine
import SwiftUI
import IOKit.pwr_mgt

// MARK: - Tile kinds

enum QuickToggleKind: String, CaseIterable, Identifiable {
    case darkMode, hideDesktopIcons, keepAwake, sleepTimer, lockScreen, screensaver, emptyTrash, ejectAll, showHiddenFiles

    var id: String { rawValue }

    var title: String {
        switch self {
        case .darkMode: "Dark mode"
        case .hideDesktopIcons: "Hide desktop icons"
        case .keepAwake: "Keep awake"
        case .sleepTimer: "Sleep timer"
        case .lockScreen: "Lock screen"
        case .screensaver: "Screensaver"
        case .emptyTrash: "Empty Trash"
        case .ejectAll: "Eject all disks"
        case .showHiddenFiles: "Show hidden files"
        }
    }

    var symbol: String {
        switch self {
        case .darkMode: "moon.fill"
        case .hideDesktopIcons: "desktopcomputer"
        case .keepAwake: "cup.and.saucer.fill"
        case .sleepTimer: "moon.zzz.fill"
        case .lockScreen: "lock.fill"
        case .screensaver: "tv.fill"
        case .emptyTrash: "trash.fill"
        case .ejectAll: "eject.fill"
        case .showHiddenFiles: "eye.fill"
        }
    }

    /// Tiles with an on/off state. Momentary actions have none.
    var isStateful: Bool {
        switch self {
        case .darkMode, .hideDesktopIcons, .keepAwake, .sleepTimer, .showHiddenFiles: true
        case .lockScreen, .screensaver, .emptyTrash, .ejectAll: false
        }
    }

    var keywords: [String] {
        switch self {
        case .darkMode: ["appearance", "theme", "dark", "light"]
        case .hideDesktopIcons: ["desktop", "icons", "finder"]
        case .keepAwake: ["caffeine", "sleep", "awake", "idle"]
        case .sleepTimer: ["sleep", "timer", "pmset"]
        case .lockScreen: ["lock", "password", "screen"]
        case .screensaver: ["screen saver", "idle"]
        case .emptyTrash: ["trash", "delete", "bin"]
        case .ejectAll: ["eject", "disk", "usb", "unmount"]
        case .showHiddenFiles: ["hidden", "dotfiles", "finder"]
        }
    }
}

struct QuickToggleDuration: Identifiable {
    let minutes: Int // 0 = indefinitely (keep awake only)
    let label: String
    var id: Int { minutes }

    static let awake: [QuickToggleDuration] = [
        .init(minutes: 15, label: "15 minutes"),
        .init(minutes: 60, label: "1 hour"),
        .init(minutes: 180, label: "3 hours"),
        .init(minutes: 0, label: "Indefinitely"),
    ]

    static let sleep: [QuickToggleDuration] = [
        .init(minutes: 15, label: "15 minutes"),
        .init(minutes: 30, label: "30 minutes"),
        .init(minutes: 60, label: "1 hour"),
        .init(minutes: 120, label: "2 hours"),
    ]
}

// MARK: - Module

@MainActor
final class QuickTogglesModule: NotchModule, ObservableObject {
    let id = "toggles"
    let title = "Quick Toggles"
    let symbol = "switch.2"
    let category = ModuleCategory.utilities
    let summary = "Dark mode, hide desktop icons, keep awake, lock screen, empty Trash and more."
    let hasNotchTab = true
    var preferredHeight: CGFloat {
        let n = shown.count
        if n == 0 { return 100 }
        let screen = NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main ?? NSScreen.screens[0]
        let width = AppSettings.shared.panelWidth(for: screen) - 50 - 8
        let columns = max(1, Int((width + 10) / 94))
        let rows = CGFloat((n + columns - 1) / columns)
        return min(24 + 8 + rows * 59 + (rows - 1) * 12 + 8, 260)
    }
    private var heightWatch: AnyCancellable?
    let permissions: [PermissionKind] = [.automation, .accessibility]

    /// Full tile order (every kind appears once).
    @Published private(set) var order: [QuickToggleKind]
    @Published private(set) var hiddenKinds: Set<QuickToggleKind>

    @Published private(set) var darkOn = false
    @Published private(set) var desktopIconsHidden = false
    @Published private(set) var hiddenFilesShown = false
    @Published private(set) var awakeOn = false
    @Published private(set) var awakeEnds: Date?
    @Published private(set) var sleepOn = false
    @Published private(set) var sleepEnds: Date?
    @Published fileprivate private(set) var commandRunning = false
    @Published fileprivate private(set) var message = ""

    private static let orderKey = prefKey("toggles", "order")
    private static let hiddenKey = prefKey("toggles", "hidden")
    private static let awakeKey = prefKey("toggles", "awakeMinutes")
    private static let sleepKey = prefKey("toggles", "sleepMinutes")
    private static let awakeLiveID = "toggles.awake"
    private static let finderLiveID = "toggles.finder"

    private var awakeAssertion: IOPMAssertionID = 0
    private var awakeWork: DispatchWorkItem?
    private var sleepWork: DispatchWorkItem?
    private var themeObserver: NSObjectProtocol?
    private var activationObserver: NSObjectProtocol?
    private let commandQueue = DispatchQueue(label: "BetterNotch.quickToggles", qos: .userInitiated)
    private var session: UUID?
    private var refreshing = false
    private var refreshPending = false
    private var commandWork: DispatchWorkItem?
    private weak var confirmation: NSAlert?
    lazy var palette = FavoritePanel(module: self)
    let wallpaper = WallpaperPicker()
    let rules = AwakeRules()

    init() {
        let saved = Self.list(Self.orderKey).compactMap { QuickToggleKind(rawValue: $0) }
        var order: [QuickToggleKind] = []
        for k in saved + QuickToggleKind.allCases where !order.contains(k) { order.append(k) }
        self.order = order
        hiddenKinds = Set(Self.list(Self.hiddenKey).compactMap { QuickToggleKind(rawValue: $0) })
    }

    private static func list(_ key: String) -> [String] {
        (UserDefaults.standard.string(forKey: key) ?? "").split(separator: ",").map(String.init)
    }

    /// Tiles the user has not hidden, in their order.
    var shown: [QuickToggleKind] { order.filter { !hiddenKinds.contains($0) } }

    var awakeDefaultMinutes: Int { UserDefaults.standard.object(forKey: Self.awakeKey) as? Int ?? 60 }
    var sleepDefaultMinutes: Int { UserDefaults.standard.object(forKey: Self.sleepKey) as? Int ?? 30 }

    // MARK: lifecycle

    func start() {
        heightWatch = NotchHeightWatch.make(moduleID: id, height: { [weak self] in self?.preferredHeight ?? 100 },
                                            publishers: [objectWillChange.map { _ in () }.eraseToAnyPublisher()])
        guard session == nil else { return }
        session = UUID()
        rules.start()
        palette.start()
        refresh()
        themeObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("AppleInterfaceThemeChangedNotification"), object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    func stop() {
        heightWatch = nil
        session = nil
        commandWork?.cancel()
        commandWork = nil
        commandRunning = false
        refreshing = false
        refreshPending = false
        message = ""
        if let confirmation, NSApp.modalWindow === confirmation.window { NSApp.abortModal() }
        rules.stop()
        palette.stop()
        wallpaper.stop()
        if let o = themeObserver { DistributedNotificationCenter.default().removeObserver(o) }
        themeObserver = nil
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        activationObserver = nil
        stopAwake()
        stopSleepTimer()
        LiveActivityCenter.shared.remove(Self.finderLiveID)
    }

    // MARK: state

    /// Reads system state off the main thread and publishes the result.
    func refresh() {
        guard let session else { return }
        darkOn = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        guard !refreshing else { refreshPending = true; return }
        refreshing = true
        commandQueue.async { [weak self] in
            let desktop = Self.finderPreference("CreateDesktop", defaultValue: true)
            let files = Self.finderPreference("AppleShowAllFiles", defaultValue: false)
            DispatchQueue.main.async {
                guard let self, self.session == session else { return }
                self.refreshing = false
                self.desktopIconsHidden = !desktop
                self.hiddenFilesShown = files
                if self.refreshPending { self.refreshPending = false; self.refresh() }
            }
        }
    }

    nonisolated private static func finderPreference(_ key: String, defaultValue: Bool) -> Bool {
        let value = Shell.run("/usr/bin/defaults", ["read", "com.apple.finder", key])
        guard value.status == 0 else { return defaultValue }
        return ["1", "true", "yes"].contains(value.out.lowercased())
    }

    func isOn(_ k: QuickToggleKind) -> Bool {
        switch k {
        case .darkMode: darkOn
        case .hideDesktopIcons: desktopIconsHidden
        case .keepAwake: awakeOn
        case .sleepTimer: sleepOn
        case .showHiddenFiles: hiddenFilesShown
        case .lockScreen, .screensaver, .emptyTrash, .ejectAll: false
        }
    }

    // MARK: layout settings

    func setHidden(_ k: QuickToggleKind, _ hide: Bool) {
        if hide { hiddenKinds.insert(k) } else { hiddenKinds.remove(k) }
        UserDefaults.standard.set(hiddenKinds.map(\.rawValue).sorted().joined(separator: ","), forKey: Self.hiddenKey)
    }

    func moveTiles(from: IndexSet, to: Int) {
        order.move(fromOffsets: from, toOffset: to)
        UserDefaults.standard.set(order.map(\.rawValue).joined(separator: ","), forKey: Self.orderKey)
    }

    // MARK: actions

    func run(_ k: QuickToggleKind) {
        guard session != nil, confirmation == nil else { return }
        message = ""
        switch k {
        case .darkMode:
            execute(failure: "Could not change Dark Mode. Check System Events access in Automation settings.") {
                Shell.run("/usr/bin/osascript", ["-e", #"tell application "System Events" to tell appearance preferences to set dark mode to not dark mode"#]).status == 0
            }
        case .hideDesktopIcons:
            toggleFinderDefault("CreateDesktop", defaultValue: true)
        case .showHiddenFiles:
            toggleFinderDefault("AppleShowAllFiles", defaultValue: false)
        case .keepAwake:
            if awakeOn { stopAwake() } else { startAwake(minutes: awakeDefaultMinutes) }
        case .sleepTimer:
            if sleepOn { stopSleepTimer() } else { startSleepTimer(minutes: sleepDefaultMinutes) }
        case .lockScreen:
            guard Permissions.isGranted(.accessibility) else {
                report("Allow Accessibility access to send the Lock Screen shortcut.")
                return
            }
            execute(failure: "Could not send the Lock Screen shortcut. Check Automation and Accessibility settings.") {
                Shell.run("/usr/bin/osascript", ["-e", #"tell application "System Events" to key code 12 using {control down, command down}"#]).status == 0
            }
        case .screensaver:
            execute(failure: "Could not start the screen saver.") {
                Shell.run("/usr/bin/open", ["-a", "ScreenSaverEngine"]).status == 0
            }
        case .emptyTrash:
            guard !commandRunning,
                  confirm("Empty the Trash?", details: "Items in the Trash will be deleted permanently.", button: "Empty Trash") else { return }
            scriptFinder("empty the trash", failure: "Could not empty the Trash.")
        case .ejectAll:
            guard !commandRunning,
                  confirm("Eject all ejectable disks?", details: "Save any work on external disks and mounted disk images first.", button: "Eject Disks") else { return }
            scriptFinder("eject (every disk whose ejectable is true)", failure: "Could not eject every disk. A disk may still be in use.")
        }
    }

    func startAwake(minutes: Int, remember: Bool = false) {
        guard session != nil, QuickToggleDuration.awake.contains(where: { $0.minutes == minutes }) else { return }
        stopAwake()
        if remember { UserDefaults.standard.set(minutes, forKey: Self.awakeKey) }
        var assertion: IOPMAssertionID = 0
        let reason = "Better Notch is keeping your Mac awake" as CFString
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason,
            &assertion
        )
        guard result == kIOReturnSuccess else { report("macOS could not start Keep Awake."); return }
        awakeAssertion = assertion
        awakeOn = true

        let ends = minutes > 0 ? Date().addingTimeInterval(Double(minutes) * 60) : nil
        awakeEnds = ends
        if let ends {
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated { self?.stopAwake() }
            }
            awakeWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + ends.timeIntervalSinceNow, execute: work)
        }

        LiveActivityCenter.shared.set(LiveActivity(
            id: Self.awakeLiveID,
            priority: 5,
            leading: AnyView(Image(systemName: "cup.and.saucer.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.accent)),
            trailing: AnyView(TileCountdown(ends: ends, fallback: "On")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.accent))
        ))
    }

    func stopAwake() {
        awakeWork?.cancel()
        awakeWork = nil
        if awakeAssertion != 0 {
            IOPMAssertionRelease(awakeAssertion)
            awakeAssertion = 0
        }
        awakeOn = false
        awakeEnds = nil
        LiveActivityCenter.shared.remove(Self.awakeLiveID)
    }

    func startSleepTimer(minutes: Int, remember: Bool = false) {
        guard session != nil, QuickToggleDuration.sleep.contains(where: { $0.minutes == minutes }) else { return }
        stopSleepTimer()
        if remember { UserDefaults.standard.set(minutes, forKey: Self.sleepKey) }
        let seconds = Double(minutes) * 60
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.sleepNow() }
        }
        sleepWork = work
        sleepEnds = Date().addingTimeInterval(seconds)
        sleepOn = true
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    func stopSleepTimer() {
        sleepWork?.cancel()
        sleepWork = nil
        sleepOn = false
        sleepEnds = nil
    }

    private func sleepNow() {
        stopSleepTimer()
        guard let token = session else { return }
        Shell.async("/usr/bin/pmset", ["sleepnow"]) { [weak self] _, status in
            guard let self, self.session == token, status != 0 else { return }
            self.report("macOS rejected the scheduled sleep request.")
        }
    }

    private func toggleFinderDefault(_ key: String, defaultValue: Bool) {
        guard !commandRunning,
              confirm("Change Finder visibility?", details: "Finder must restart to apply this setting. Wait for any Finder file operations to finish first.", button: "Apply and Restart Finder") else { return }
        execute(failure: "Could not apply the Finder setting. If the preference changed, relaunch Finder to apply it.") {
            let value = Self.finderPreference(key, defaultValue: defaultValue) ? "false" : "true"
            guard Shell.run("/usr/bin/defaults", ["write", "com.apple.finder", key, "-bool", value]).status == 0 else { return false }
            if Shell.run("/usr/bin/killall", ["Finder"]).status == 0 { return true }
            return Shell.run("/usr/bin/open", ["-a", "Finder"]).status == 0
        }
    }

    private func execute(failure: String, operation: @escaping @Sendable () -> Bool) {
        guard let token = session, !commandRunning else { return }
        commandRunning = true
        let work = DispatchWorkItem { [weak self] in
            let success = operation()
            DispatchQueue.main.async {
                guard let self, self.session == token else { return }
                self.commandRunning = false
                self.commandWork = nil
                if !success { self.report(failure) }
                self.refresh()
            }
        }
        commandWork = work
        commandQueue.async(execute: work)
    }

    private func scriptFinder(_ command: String, failure: String) {
        guard AppleScript.isRunning("com.apple.finder") else {
            report("Finder is not running.")
            return
        }
        let source = """
        if application id "com.apple.finder" is running then
            tell application id "com.apple.finder" to \(command)
        else
            return "Finder is not running"
        end if
        """
        execute(failure: "\(failure) Check Finder access in Automation settings.") {
            let result = Shell.run("/usr/bin/osascript", ["-e", source])
            return result.status == 0 && result.out != "Finder is not running"
        }
    }

    private func report(_ message: String) {
        self.message = message
        LiveActivityCenter.shared.flash(LiveActivity(
            id: Self.finderLiveID,
            leading: AnyView(Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)),
            trailing: AnyView(EmptyView()),
            below: AnyView(Text(message).font(.system(size: 11)).lineLimit(1).notchHelp(message).foregroundStyle(.white))
        ))
    }

    private func confirm(_ title: String, details: String, button: String) -> Bool {
        let token = session
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = details
        alert.alertStyle = .warning
        alert.addButton(withTitle: button).keyEquivalent = ""
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        NSApp.activate(ignoringOtherApps: true)
        confirmation = alert
        defer { confirmation = nil }
        return alert.runModal() == .alertFirstButtonReturn && session == token
    }

    // MARK: Command Bar / menu bar

    func quickActions() -> [QuickAction] {
        [QuickAction(id: "toggles.wallpaper", title: "Choose Wallpaper…", symbol: "photo.on.rectangle") { [weak self] in
            guard let self, self.session != nil else { return }
            self.wallpaper.choose()
        }, QuickAction(id: "toggles.panel", title: "Quick Panel", symbol: "square.grid.3x2") { [weak self] in
            self?.palette.toggle()
        }] + QuickToggleKind.allCases.map { k in
            let state: (() -> Bool)? = k.isStateful ? { [weak self] in self?.isOn(k) ?? false } : nil
            return QuickAction(
                id: "toggles.\(k.rawValue)",
                title: k.title,
                symbol: k.symbol,
                keywords: k.keywords,
                isOn: state,
                perform: { [weak self] in self?.run(k) }
            )
        }
    }

    // MARK: views

    func notchView() -> AnyView { AnyView(QuickTogglesNotchView(module: self)) }

    func widgetView() -> AnyView? { AnyView(QuickTogglesWidget(module: self)) }

    func settingsView() -> AnyView? { AnyView(QuickTogglesSettings(module: self)) }
}

// MARK: - Views

/// "59:59" countdown that ticks by itself, or a fallback text when there is no end.
private struct TileCountdown: View {
    let ends: Date?
    let fallback: String

    var body: some View {
        let now = Date()
        if let ends {
            Text(timerInterval: min(now, ends)...ends, countsDown: true).monospacedDigit()
        } else {
            Text(fallback)
        }
    }
}

private struct QuickTogglesNotchView: View {
    @ObservedObject var module: QuickTogglesModule

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            NotchHeader("Quick Toggles", subtitle: module.message.isEmpty ? nil : module.message)
            if module.shown.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "switch.2").font(.system(size: 18)).foregroundStyle(Theme.tertiary)
                    Text("No tiles shown").font(.system(size: 12, weight: .semibold))
                    Text("Turn tiles on in Quick Toggles settings.").font(.system(size: 11)).foregroundStyle(Theme.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical) {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 10, alignment: .top)], spacing: 12) {
                        ForEach(module.shown) { k in
                            QuickToggleTile(module: module, kind: k)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .padding(.horizontal, 4)
    }
}

private struct QuickTogglesWidget: View {
    @ObservedObject var module: QuickTogglesModule
    @Environment(\.dashboardTitlesWidget) private var titled

    var body: some View {
        // The widget shows the first four visible tiles, so reordering in Settings picks the favourites.
        VStack(alignment: .leading, spacing: 8) {
            if !titled { NotchLabel(text: "Quick toggles") }
            if module.shown.isEmpty {
                Text("No tiles shown").font(.system(size: 11)).foregroundStyle(Theme.secondary)
            } else {
                HStack(spacing: 8) {
                    ForEach(Array(module.shown.prefix(4))) { k in
                        QuickToggleSquare(module: module, kind: k)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct QuickToggleSquare: View {
    @ObservedObject var module: QuickTogglesModule
    let kind: QuickToggleKind
    @State private var hover = false

    private var tint: Color {
        switch kind {
        case .darkMode: Theme.purple
        case .hideDesktopIcons: Theme.blue
        case .keepAwake: Theme.orange
        case .sleepTimer: Theme.blue
        case .lockScreen: Theme.yellow
        case .screensaver: Theme.purple
        case .emptyTrash: Theme.red
        case .ejectAll: Theme.orange
        case .showHiddenFiles: Theme.green
        }
    }

    var body: some View {
        let on = kind.isStateful && module.isOn(kind)
        Button { module.run(kind) } label: {
            VStack(spacing: 3) {
                Image(systemName: kind.symbol)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 36, height: 36)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.white.opacity(on ? 0.18 : hover ? 0.12 : 0.07)))
                Circle().fill(on ? tint : .clear).frame(width: 3.5, height: 3.5)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .notchHelp(kind.title)
        .accessibilityLabel(kind.title)
        .accessibilityValue(kind.isStateful ? (on ? "On" : "Off") : "")
        .disabled(module.commandRunning && kind != .keepAwake && kind != .sleepTimer)
    }
}

private struct QuickToggleTile: View {
    @ObservedObject var module: QuickTogglesModule
    let kind: QuickToggleKind
    var compact = false
    @State private var hover = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let on = kind.isStateful && module.isOn(kind)
        let size: CGFloat = compact ? 34 : 42
        ZStack(alignment: .topTrailing) {
            Button { module.run(kind) } label: {
                VStack(spacing: 5) {
                    Image(systemName: kind.symbol)
                        .font(.system(size: compact ? 14 : 17, weight: .semibold))
                        .foregroundStyle(on ? Color.black : Color.white)
                        .frame(width: size, height: size)
                        .background(Circle().fill(on ? Color.white : Color.white.opacity(hover ? 0.20 : 0.12)))
                    if !compact {
                        Group { if showsCountdown { countdown } else { Text(label) } }
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(on ? Color.white : Theme.secondary)
                            .lineLimit(1).minimumScaleFactor(0.8)
                    }
                }
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
                .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: on)
            }
            .buttonStyle(.plain)
            .onHover { hover = $0 }
            .notchHelp(kind.title)
            .accessibilityLabel(kind.title)
            .accessibilityValue(kind.isStateful ? (on ? "On" : "Off") : "")
            .disabled(module.commandRunning && kind != .keepAwake && kind != .sleepTimer)

            if !compact, kind == .keepAwake {
                DurationMenu(options: QuickToggleDuration.awake) { module.startAwake(minutes: $0, remember: true) }
            }
            if !compact, kind == .sleepTimer {
                DurationMenu(options: QuickToggleDuration.sleep) { module.startSleepTimer(minutes: $0, remember: true) }
            }
        }
    }

    private var short: String {
        switch kind {
        case .darkMode: "Dark mode"
        case .hideDesktopIcons: "Desktop icons"
        case .keepAwake: "Awake"
        case .sleepTimer: "Sleep timer"
        case .lockScreen: "Lock"
        case .screensaver: "Screensaver"
        case .emptyTrash: "Empty Trash"
        case .ejectAll: "Eject all"
        case .showHiddenFiles: "Hidden files"
        }
    }

    @ViewBuilder private var countdown: some View {
        if kind == .keepAwake, module.awakeOn { TileCountdown(ends: module.awakeEnds, fallback: "On") }
        else if kind == .sleepTimer, module.sleepOn { TileCountdown(ends: module.sleepEnds, fallback: "Set") }
    }

    private var label: String { short }
    private var showsCountdown: Bool { (kind == .keepAwake && module.awakeOn) || (kind == .sleepTimer && module.sleepOn) }
}

/// Small chevron in a tile corner that starts the tile with a chosen duration.
private struct DurationMenu: View {
    let options: [QuickToggleDuration]
    let onPick: (Int) -> Void

    var body: some View {
        Menu {
            ForEach(options) { o in
                Button(o.label) { onPick(o.minutes) }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(Theme.secondary)
                .frame(width: 16, height: 16)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .padding(.trailing, 4)
        .notchHelp("Choose duration")
        .accessibilityLabel("Choose duration")
    }
}

private struct QuickTogglesSettings: View {
    @ObservedObject var module: QuickTogglesModule
    @AppStorage(prefKey("toggles", "awakeMinutes")) private var awakeMinutes = 60
    @AppStorage(prefKey("toggles", "sleepMinutes")) private var sleepMinutes = 30

    var body: some View {
        Form {
            FavoritePanelSettings(panel: module.palette)
            Section("Wallpaper") {
                ForEach(NSScreen.screens, id: \.displayID) { screen in
                    LabeledContent(screen.localizedName) {
                        Button("Choose image…") { module.wallpaper.choose(screen) }
                    }
                }
            }
            Section {
                ForEach(module.order) { k in
                    Toggle(isOn: Binding(
                        get: { !module.hiddenKinds.contains(k) },
                        set: { module.setHidden(k, !$0) }
                    )) {
                        Label(k.title, systemImage: k.symbol)
                    }
                }
                .onMove { module.moveTiles(from: $0, to: $1) }
            } header: {
                Text("Tiles")
            } footer: {
                Text("Drag to reorder. The dashboard widget shows the first four visible tiles.")
            }

            Section("Keep awake") {
                AwakeRuleSettings(rules: module.rules)
                Picker("Default duration", selection: $awakeMinutes) {
                    ForEach(QuickToggleDuration.awake) { Text($0.label).tag($0.minutes) }
                }
            }

            Section("Sleep timer") {
                Picker("Sleep after", selection: $sleepMinutes) {
                    ForEach(QuickToggleDuration.sleep) { Text($0.label).tag($0.minutes) }
                }
                Text("Sleep is requested once at the end of the timer. macOS can reject the request.")
            }
            Section("Permissions") {
                Text("Dark Mode and Finder actions may ask to control System Events or Finder. Lock Screen also needs Accessibility access.")
                    .foregroundStyle(.secondary)
                Button("Open Automation Settings") { Permissions.request(.automation) }
                if !Permissions.isGranted(.accessibility) { PermissionNeededView(kind: .accessibility) }
            }
        }
        .formStyle(.grouped)
    }
}
