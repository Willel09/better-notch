import AppKit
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
    let preferredHeight: CGFloat = 170
    let permissions: [PermissionKind] = [.automation]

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
    let palette = FavoritePanel()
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
        rules.start()
        palette.bind()
        refresh()
        themeObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("AppleInterfaceThemeChangedNotification"), object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    func stop() {
        rules.stop()
        palette.stop()
        if let o = themeObserver { DistributedNotificationCenter.default().removeObserver(o) }
        themeObserver = nil
        stopAwake()
        stopSleepTimer()
        LiveActivityCenter.shared.remove(Self.finderLiveID)
    }

    // MARK: state

    /// Reads system state off the main thread and publishes the result.
    func refresh() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let style = Shell.run("/usr/bin/defaults", ["read", "-g", "AppleInterfaceStyle"]).out
            let desktop = Shell.run("/usr/bin/defaults", ["read", "com.apple.finder", "CreateDesktop"]).out.lowercased()
            let files = Shell.run("/usr/bin/defaults", ["read", "com.apple.finder", "AppleShowAllFiles"]).out.lowercased()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.darkOn = style == "Dark"
                    // CreateDesktop is unset by default, which means icons are shown.
                    self?.desktopIconsHidden = ["0", "false", "no"].contains(desktop)
                    self?.hiddenFilesShown = ["1", "true", "yes"].contains(files)
                }
            }
        }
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
        switch k {
        case .darkMode:
            osascript(#"tell application "System Events" to tell appearance preferences to set dark mode to not dark mode"#)
        case .hideDesktopIcons:
            setFinderDefault("CreateDesktop", value: desktopIconsHidden ? "true" : "false")
        case .showHiddenFiles:
            setFinderDefault("AppleShowAllFiles", value: hiddenFilesShown ? "false" : "true")
        case .keepAwake:
            if awakeOn { stopAwake() } else { startAwake(minutes: awakeDefaultMinutes) }
        case .sleepTimer:
            if sleepOn { stopSleepTimer() } else { startSleepTimer(minutes: sleepDefaultMinutes) }
        case .lockScreen:
            let cgSession = "/System/Library/CoreServices/Menu Extras/User.menu/Contents/Resources/CGSession"
            if FileManager.default.fileExists(atPath: cgSession) {
                Shell.async(cgSession, ["-suspend"]) { _, _ in }
            } else {
                Shell.async("/usr/bin/pmset", ["displaysleepnow"]) { _, _ in }
            }
        case .screensaver:
            Shell.async("/usr/bin/open", ["-a", "ScreenSaverEngine"]) { _, _ in }
        case .emptyTrash:
            confirmEmptyTrash()
        case .ejectAll:
            scriptFinder("eject (every disk whose ejectable is true)")
        }
    }

    func startAwake(minutes: Int, remember: Bool = false) {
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
        guard result == kIOReturnSuccess else { return }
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
        Shell.async("/usr/bin/pmset", ["sleepnow"]) { _, _ in }
    }

    private func setFinderDefault(_ key: String, value: String) {
        // Finder reads these keys at launch, so it has to restart to apply them.
        Shell.async("/bin/sh", ["-c", "/usr/bin/defaults write com.apple.finder \(key) -bool \(value) && /usr/bin/killall Finder"]) { [weak self] _, _ in
            self?.refresh()
        }
    }

    private func osascript(_ source: String) {
        Shell.async("/usr/bin/osascript", ["-e", source]) { [weak self] _, _ in
            self?.refresh()
        }
    }

    private func scriptFinder(_ command: String) {
        guard AppleScript.isRunning("com.apple.finder") else {
            flashFinderUnavailable()
            return
        }
        let source = """
        if application id "com.apple.finder" is running then
            tell application id "com.apple.finder" to \(command)
        else
            return "Finder is not running"
        end if
        """
        Shell.async("/usr/bin/osascript", ["-e", source]) { [weak self] output, _ in
            guard let self, ModuleRegistry.shared.isEnabled(self.id) else { return }
            if output == "Finder is not running" { self.flashFinderUnavailable() }
            self.refresh()
        }
    }

    private func flashFinderUnavailable() {
        LiveActivityCenter.shared.flash(LiveActivity(
            id: Self.finderLiveID,
            leading: AnyView(Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)),
            trailing: AnyView(EmptyView()),
            below: AnyView(Text("Finder is not running").font(.system(size: 11)).foregroundStyle(.white))
        ))
    }

    private func confirmEmptyTrash() {
        let alert = NSAlert()
        alert.messageText = "Empty the Trash?"
        alert.informativeText = "Items in the Trash will be deleted permanently."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Empty Trash")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        scriptFinder("empty the trash")
    }

    // MARK: Command Bar / menu bar

    func quickActions() -> [QuickAction] {
        [QuickAction(id: "toggles.wallpaper", title: "Choose Wallpaper…", symbol: "photo.on.rectangle") {
            WallpaperPicker.choose()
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
        if let ends, ends > Date() {
            Text(timerInterval: Date()...ends, countsDown: true).monospacedDigit()
        } else {
            Text(fallback)
        }
    }
}

private struct QuickTogglesNotchView: View {
    @ObservedObject var module: QuickTogglesModule

    var body: some View {
        if module.shown.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: "switch.2").font(.system(size: 22)).foregroundStyle(Theme.tertiary)
                Text("No tiles shown").font(.system(size: 12, weight: .semibold))
                Text("Turn tiles on in Quick Toggles settings.").font(.system(size: 11)).foregroundStyle(Theme.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView(.vertical, showsIndicators: false) {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 8)], spacing: 8) {
                    ForEach(module.shown) { k in
                        QuickToggleTile(module: module, kind: k)
                    }
                }
                .padding(.vertical, 1)
            }
        }
    }
}

private struct QuickTogglesWidget: View {
    @ObservedObject var module: QuickTogglesModule

    var body: some View {
        // The widget shows the first four visible tiles, so reordering in Settings picks the favourites.
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 6) {
            ForEach(Array(module.shown.prefix(4))) { k in
                QuickToggleTile(module: module, kind: k, compact: true)
            }
        }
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
        ZStack(alignment: .trailing) {
            Button { module.run(kind) } label: {
                HStack(spacing: 8) {
                    Image(systemName: kind.symbol)
                        .font(.system(size: compact ? 11 : 12, weight: .semibold))
                        .frame(width: compact ? 22 : 26, height: compact ? 22 : 26)
                        .background(Circle().fill(on ? Color.black.opacity(0.16) : Color.white.opacity(hover ? 0.14 : 0.08)))
                    if !compact {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(kind.title)
                                .font(.system(size: 11, weight: .semibold))
                                .lineLimit(1)
                            if let sub = subtitle {
                                sub.font(.system(size: 9)).opacity(0.75).lineLimit(1)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                }
                .padding(.horizontal, compact ? 0 : 9)
                .padding(.vertical, compact ? 9 : 7)
                .frame(maxWidth: .infinity, alignment: compact ? .center : .leading)
                .help(kind.title)
                .foregroundStyle(on ? Color.black : Color.white)
                .background(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(on ? Theme.accent : (hover ? Theme.cardHover : Theme.card))
                )
                .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(on ? Color.clear : Theme.stroke, lineWidth: 0.5))
                .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: on)
            }
            .buttonStyle(.plain)
            .onHover { hover = $0 }
            .accessibilityValue(kind.isStateful ? (on ? "On" : "Off") : "")

            if !compact, kind == .keepAwake {
                DurationMenu(options: QuickToggleDuration.awake) { minutes in
                    module.startAwake(minutes: minutes, remember: true)
                }
            }
            if !compact, kind == .sleepTimer {
                DurationMenu(options: QuickToggleDuration.sleep) { minutes in
                    module.startSleepTimer(minutes: minutes, remember: true)
                }
            }
        }
    }

    private var subtitle: AnyView? {
        if kind == .keepAwake, module.awakeOn {
            return AnyView(TileCountdown(ends: module.awakeEnds, fallback: "On · indefinitely"))
        }
        if kind == .sleepTimer, module.sleepOn {
            return AnyView(TileCountdown(ends: module.sleepEnds, fallback: "Scheduled"))
        }
        return nil
    }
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
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.secondary)
                .frame(width: 20, height: 20)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .padding(.trailing, 6)
        .help("Choose duration")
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
                        Button("Choose image…") { WallpaperPicker.choose(screen) }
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
            }
        }
        .formStyle(.grouped)
    }
}
