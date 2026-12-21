import AppKit
import EventKit
import SwiftUI

/// Home tab: four widget slots, named profiles that switch by schedule or Focus,
/// an app/folder launcher, macOS Shortcuts, quotes and a clock card, plus widgets
/// contributed by other installed modules.
@MainActor
final class DashboardModule: NotchModule, ObservableObject {
    nonisolated static let slotCount = 4
    nonisolated static let maxSlots = 8

    let id = "dashboard"
    let title = "Dashboard"
    let symbol = "square.grid.2x2.fill"
    let category = ModuleCategory.notch
    let summary = "Widget rows with profiles, schedules, a launcher, Shortcuts, a calculator and day progress."
    let hasNotchTab = true
    var preferredHeight: CGFloat {
        // Header row (title, profile chip, buttons) + one or two widget rows split by a hairline.
        let rows = CGFloat(active.rows)
        let row: CGFloat = compact ? 92 : 112
        return min(260, 30 + rows * row + (rows - 1) * 9)
    }

    @AppStorage(prefKey("dashboard", "compact")) var compact = false { didSet { relayout() } }
    @AppStorage(prefKey("dashboard", "showHeaderBar")) var showHeaderBar = true { didSet { relayout() } }
    @AppStorage(prefKey("dashboard", "announceSwitch")) var announceSwitch = true
    /// Title row (icon + name) above widgets that other features provide.
    @AppStorage(prefKey("dashboard", "widgetTitles")) var widgetTitles = true { didSet { objectWillChange.send() } }
    /// Working hours for the Day progress card, minutes after midnight.
    @AppStorage(prefKey("dashboard", "workStart")) var workStart = 9 * 60 { didSet { objectWillChange.send() } }
    @AppStorage(prefKey("dashboard", "workEnd")) var workEnd = 18 * 60 { didSet { objectWillChange.send() } }
    /// "flat" = widgets on black separated by hairlines, "cards" = rounded cards.
    @AppStorage(prefKey("dashboard", "style")) var styleRaw = "flat" { didSet { objectWillChange.send() } }
    var flat: Bool { styleRaw == "flat" }
    @AppStorage(prefKey("dashboard", "useFocus")) var useFocus = false { didSet { evaluate() } }
    @AppStorage(prefKey("dashboard", "quotesBuiltIn")) var quotesBuiltIn = true { didSet { objectWillChange.send() } }
    @AppStorage(prefKey("dashboard", "actionsStyle")) var actionsStyleRaw = LauncherStyle.icons.rawValue { didSet { objectWillChange.send() } }

    @Published var profiles: [DashProfile] = [] {
        didSet {
            DashStore.save(profiles, "profiles")
            if oldValue.first(where: { $0.id == activeID })?.rows != active.rows { relayout() }
        }
    }
    @Published var schedules: [DashSchedule] = [] { didSet { DashStore.save(schedules, "schedules"); evaluate() } }
    @Published var focusRules: [DashFocusRule] = [] { didSet { DashStore.save(focusRules, "focusRules"); evaluate() } }
    @Published var launchers: [LauncherSet] = [] { didSet { DashStore.save(launchers, "launchers") } }
    @Published var actionNames: [String] = [] { didSet { DashStore.save(actionNames, "actions") } }

    /// Profile currently on screen.
    @Published private(set) var activeID: String = ""
    /// Why it is active ("Manual", "Schedule", "Focus: Work", "Default").
    @Published private(set) var activeReason = "Default"
    @Published private(set) var activeFocus: String?

    private var manualID: String? { didSet { UserDefaults.standard.set(manualID, forKey: prefKey("dashboard", "manualID")) } }
    private var manualUntil: Date? { didSet { UserDefaults.standard.set(manualUntil, forKey: prefKey("dashboard", "manualUntil")) } }
    private var timer: Timer?
    private var started = false
    private var calendarObserver: NSObjectProtocol?

    init() {
        loadConfig()
    }

    var actionsStyle: LauncherStyle { LauncherStyle(rawValue: actionsStyleRaw) ?? .icons }

    // MARK: lifecycle

    func start() {
        guard !started else { return }
        MXAppCatalog.shared.rescan()
        if !actionNames.isEmpty { MXShortcuts.shared.reload() }
        evaluate()
        started = true
        let t = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        calendarObserver = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { DashAgenda.shared.refresh(force: true) }
        }
        tick()
    }

    func stop() {
        started = false
        timer?.invalidate()
        timer = nil
        if let o = calendarObserver { NotificationCenter.default.removeObserver(o) }
        calendarObserver = nil
        LiveActivityCenter.shared.remove("dashboard.profile")
        LiveActivityCenter.shared.remove("dashboard.shortcut")
    }

    private func loadConfig() {
        profiles = DashStore.load("profiles", as: [DashProfile].self) ?? []
        schedules = DashStore.load("schedules", as: [DashSchedule].self) ?? []
        focusRules = DashStore.load("focusRules", as: [DashFocusRule].self) ?? []
        launchers = DashStore.load("launchers", as: [LauncherSet].self) ?? []
        actionNames = DashStore.load("actions", as: [String].self) ?? []
        manualID = UserDefaults.standard.string(forKey: prefKey("dashboard", "manualID"))
        manualUntil = UserDefaults.standard.object(forKey: prefKey("dashboard", "manualUntil")) as? Date

        if launchers.isEmpty {
            let starter = ["/System/Applications/Mail.app", "/Applications/Safari.app", "/System/Applications/Notes.app",
                           "/System/Applications/Calendar.app", "/System/Applications/Music.app", NSHomeDirectory() + "/Downloads"]
            launchers = [LauncherSet(name: "Favorites", items: starter.filter { FileManager.default.fileExists(atPath: $0) }.map { LauncherItem(path: $0) })]
        }
        if profiles.isEmpty {
            // Carry over the old single-row widget choice.
            let legacy = (UserDefaults.standard.string(forKey: prefKey("dashboard", "widgets")) ?? "").split(separator: ",").map(String.init)
            var slots = legacy.prefix(Self.slotCount).map { DashSlot(kind: .module, ref: $0) }
            while slots.count < Self.maxSlots { slots.append(DashSlot()) }
            var work = DashProfile(name: "Work", symbol: "briefcase.fill", rows: 2)
            work.slots = [DashSlot(kind: .clock), DashSlot(), DashSlot(), DashSlot(kind: .progress),
                          DashSlot(kind: .launcher, ref: launchers[0].id, wide: true), DashSlot(kind: .calculator), DashSlot(kind: .quote)]
            work.slots.append(DashSlot())
            profiles = [DashProfile(name: "Home", symbol: "house.fill", slots: slots), work]
        }
        activeID = profiles[0].id
    }

    // MARK: profile switching

    var active: DashProfile { profiles.first { $0.id == activeID } ?? profiles.first ?? DashProfile(name: "Home") }

    private func tick() {
        DashAgenda.shared.refresh()
        guard useFocus, !focusRules.isEmpty else {
            if activeFocus != nil { activeFocus = nil }
            evaluate()
            return
        }
        Task.detached(priority: .utility) {
            let name = MXFocus.activeName()
            await MainActor.run {
                self.activeFocus = name
                self.evaluate()
            }
        }
    }

    /// Picks the profile: manual choice (until the next scheduled change) > Focus rule > schedule > first profile.
    func evaluate(now: Date = Date()) {
        guard !profiles.isEmpty else { return }
        var pick = profiles[0].id
        var reason = "Default"
        if let s = schedules.first(where: { $0.matches(now) && profile($0.profileID) != nil }) {
            pick = s.profileID; reason = "Schedule · \(s.summary)"
        }
        if useFocus, let f = activeFocus, let r = focusRules.first(where: { $0.focusName == f && profile($0.profileID) != nil }) {
            pick = r.profileID; reason = "Focus · \(f)"
        }
        if let m = manualID, profile(m) != nil {
            if let until = manualUntil, until <= now {
                manualID = nil; manualUntil = nil
            } else {
                pick = m; reason = manualUntil == nil ? "Pinned" : "Manual"
            }
        }
        activeReason = reason
        if pick != activeID {
            let wasSet = !activeID.isEmpty
            let oldRows = active.rows
            activeID = pick
            if active.rows != oldRows { relayout() }
            if wasSet && reason != "Manual" && reason != "Pinned" && announceSwitch && started { announce() }
        }
    }

    func profile(_ id: String) -> DashProfile? { profiles.first { $0.id == id } }

    /// Manual switch. Holds until the next scheduled boundary unless pinned.
    func select(_ id: String, pin: Bool = false) {
        manualID = id
        manualUntil = pin ? nil : nextBoundary(after: Date())
        evaluate()
        objectWillChange.send()
    }

    func clearManual() {
        manualID = nil
        manualUntil = nil
        evaluate()
    }

    var isManual: Bool { manualID != nil }

    /// Next schedule start/end, or tomorrow at 04:00 when nothing is scheduled.
    func nextBoundary(after now: Date) -> Date {
        if let d = DashSchedule.nextBoundary(of: schedules, after: now) { return d }
        let cal = Calendar.current
        return cal.date(byAdding: .hour, value: 28, to: cal.startOfDay(for: now)) ?? now.addingTimeInterval(86400)
    }

    private func announce() {
        let p = active
        LiveActivityCenter.shared.flash(LiveActivity(
            id: "dashboard.profile", priority: 100,
            leading: AnyView(Image(systemName: p.symbol).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.accent)),
            trailing: AnyView(Text(p.name).font(.system(size: 11, weight: .semibold)).foregroundStyle(.white).lineLimit(1))),
            seconds: 2.5)
    }

    /// The notch reads `preferredHeight` when it re-renders; nudge it after a height change.
    private func relayout() {
        objectWillChange.send()
        // init() runs inside ModuleRegistry.shared's initializer; touching it there deadlocks (crash at launch).
        guard started else { return }
        ModuleRegistry.shared.objectWillChange.send()
    }

    // MARK: editing helpers

    func updateActive(_ change: (inout DashProfile) -> Void) {
        guard let i = profiles.firstIndex(where: { $0.id == activeID }) else { return }
        change(&profiles[i])
    }

    func setSlot(_ index: Int, _ slot: DashSlot) {
        updateActive { p in
            while p.slots.count < Self.maxSlots { p.slots.append(DashSlot()) }
            p.slots[index] = slot
        }
    }

    func addProfile(name: String, copying: DashProfile? = nil) -> String {
        var p = copying ?? DashProfile(name: name)
        p.id = UUID().uuidString
        p.name = name
        profiles.append(p)
        return p.id
    }

    func deleteProfile(_ id: String) {
        guard profiles.count > 1 else { return }
        profiles.removeAll { $0.id == id }
        schedules.removeAll { $0.profileID == id }
        focusRules.removeAll { $0.profileID == id }
        if manualID == id { manualID = nil; manualUntil = nil }
        evaluate()
    }

    func launcher(_ id: String) -> LauncherSet? { launchers.first { $0.id == id } }

    func updateLauncher(_ id: String, _ change: (inout LauncherSet) -> Void) {
        guard let i = launchers.firstIndex(where: { $0.id == id }) else { return }
        change(&launchers[i])
    }

    func addToLauncher(_ id: String, paths: [String]) {
        updateLauncher(id) { set in
            for p in paths where !set.items.contains(where: { $0.path == p }) { set.items.append(LauncherItem(path: p)) }
        }
    }

    /// Feature widgets the user can put in a slot.
    var widgetCandidates: [NotchModule] {
        ModuleRegistry.shared.enabled.filter { $0.id != id && $0.widgetView() != nil }
    }

    /// Resolved slots for the active profile: `.auto` fills with unused feature widgets,
    /// wide slots take two widths, and the total never exceeds four.
    struct Resolved: Identifiable {
        let index: Int
        let slot: DashSlot
        let module: NotchModule?
        let moduleID: String
        var id: String { "\(index)-\(slot.kind.rawValue)-\(slot.ref)-\(moduleID)" }
        var units: Int { slot.wide ? 2 : 1 }
    }

    /// One array per visible row.
    func resolvedRows() -> [[Resolved]] {
        let p = active
        let candidates = widgetCandidates
        let shown = Array(p.slots.prefix(p.rows * Self.slotCount))
        var autoPool = candidates.filter { c in !shown.contains { $0.kind == .module && $0.ref == c.id } }
        var rows: [[Resolved]] = []
        for r in 0..<p.rows {
            var units = 0
            var out: [Resolved] = []
            for i in (r * Self.slotCount)..<min(shown.count, (r + 1) * Self.slotCount) {
                guard units < Self.slotCount else { break }
                var slot = shown[i]
                if slot.wide && units + 2 > Self.slotCount { slot.wide = false }
                var module: NotchModule?
                switch slot.kind {
                case .auto:
                    if !autoPool.isEmpty { module = autoPool.removeFirst() } else { slot.kind = .empty }
                case .module:
                    module = candidates.first { $0.id == slot.ref }
                    if module == nil { slot.kind = .empty }
                default: break
                }
                out.append(Resolved(index: i, slot: slot, module: module, moduleID: module?.id ?? ""))
                units += slot.wide ? 2 : 1
            }
            rows.append(out)
        }
        return rows
    }

    // MARK: NotchModule

    func notchView() -> AnyView { AnyView(DashboardView(module: self)) }

    func settingsView() -> AnyView? { AnyView(DashboardSettings(module: self)) }

    func quickActions() -> [QuickAction] {
        var list = profiles.map { p in
            QuickAction(id: "dashboard.profile.\(p.id)", title: "Dashboard profile: \(p.name)", symbol: p.symbol,
                        keywords: ["profile", "dashboard", p.name.lowercased()], isOn: { [weak self] in self?.activeID == p.id }) { [weak self] in
                self?.select(p.id)
            }
        }
        list.append(QuickAction(id: "dashboard.profile.auto", title: "Dashboard profile: automatic", symbol: "clock.arrow.2.circlepath",
                                keywords: ["profile", "schedule", "focus"]) { [weak self] in self?.clearManual() })
        for set in launchers {
            for item in set.items where item.exists {
                list.append(QuickAction(id: "dashboard.launch.\(item.id)", title: "Open \(item.displayName)", symbol: "arrow.up.forward.app",
                                        keywords: ["launch", "open", set.name.lowercased()]) {
                    NSWorkspace.shared.open(URL(fileURLWithPath: item.path))
                })
            }
        }
        for name in actionNames {
            list.append(QuickAction(id: "dashboard.shortcut.\(name)", title: "Run shortcut \(name)", symbol: "bolt.fill",
                                    keywords: ["shortcut", "run", "action"]) { MXShortcuts.shared.run(name) })
        }
        return list
    }
}
