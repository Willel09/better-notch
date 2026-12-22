import AppKit
import SwiftUI

// MARK: - Module contract
//
// Every feature in Better Notch is a module. A module lives in
// Sources/BetterNotch/Modules/<Name>/ and is registered in ModuleList.swift.
// Modules that the user has not installed are never started and never shown.

enum ModuleCategory: String, CaseIterable, Identifiable {
    case notch = "Notch"
    case media = "Media & Sound"
    case productivity = "Productivity"
    case system = "System"
    case windows = "Windows & Input"
    case files = "Clipboard & Files"
    case dev = "Code & AI"
    case utilities = "Utilities"
    var id: String { rawValue }
}

enum PermissionKind: String, CaseIterable, Identifiable {
    case accessibility, calendars, reminders, automation, screenRecording, fullDiskAccess, location, camera, bluetooth
    var id: String { rawValue }
}

/// A command any module can expose to the Command Bar, the menu bar panel and the Quick panel.
struct QuickAction: Identifiable {
    let id: String
    let title: String
    let symbol: String
    var keywords: [String] = []
    /// Optional: current on/off state for toggles.
    var isOn: (() -> Bool)? = nil
    let perform: () -> Void
}

@MainActor
protocol NotchModule: AnyObject {
    /// Stable identifier, lowercase, e.g. "media". Used for prefs keys: "module.<id>.<key>".
    var id: String { get }
    var title: String { get }
    /// SF Symbol name.
    var symbol: String { get }
    var category: ModuleCategory { get }
    /// One sentence shown in the Features hub.
    var summary: String { get }
    var defaultEnabled: Bool { get }
    var permissions: [PermissionKind] { get }

    /// true -> shows as a tab in the expanded notch with `notchView()`.
    var hasNotchTab: Bool { get }
    /// Preferred content height of `notchView()` incl. its header row (tab bar excluded), clamped to 90…300.
    /// May depend on content: post `.notchTabContentChanged` when it changes and the open panel animates to it.
    var preferredHeight: CGFloat { get }
    /// true -> the tab has nothing to show right now and is hidden from the tab bar, rail, ⌃⇥ and "…"
    /// (Settings → Notch tabs → "Hide tabs with nothing to show"). Post `.notchTabContentChanged`
    /// whenever this flips. An explicit `Notch.open(tab:)` still opens it. Dashboard is never hidden.
    var tabIsEmpty: Bool { get }

    /// Called when the module is installed/enabled (also at launch). Start timers/monitors here.
    func start()
    /// Called when the module is uninstalled/disabled. Tear everything down.
    func stop()

    func notchView() -> AnyView
    /// Small (≈ 150x110) card for the Dashboard module. nil = no widget.
    func widgetView() -> AnyView?
    /// Settings pane shown under the module's name in Settings.
    func settingsView() -> AnyView?
    /// Commands for Command Bar / menu bar.
    func quickActions() -> [QuickAction]
}

extension NotchModule {
    var defaultEnabled: Bool { true }
    var permissions: [PermissionKind] { [] }
    var hasNotchTab: Bool { false }
    var preferredHeight: CGFloat { 170 }
    var tabIsEmpty: Bool { false }
    func start() {}
    func stop() {}
    func notchView() -> AnyView { AnyView(EmptyView()) }
    func widgetView() -> AnyView? { nil }
    func settingsView() -> AnyView? { nil }
    func quickActions() -> [QuickAction] { [] }
}

/// Modules that want to own the notch while files are dragged over it (Drop Actions / Shelf).
@MainActor
protocol NotchDropZoneProvider: NotchModule {
    /// Lower comes first.
    var dropZoneOrder: Int { get }
    /// View shown while the user drags files over the notch. Use `.onDrop` inside.
    func dropZoneView() -> AnyView
}

// MARK: - Presets

/// Shared feature sets used by first launch, onboarding and the Features hub.
@MainActor
enum ModulePresets {
    static let essentials = ["dashboard", "media", "calendar", "weather", "shelf", "dropactions", "hud", "battery",
                             "clipboard", "toggles", "timer", "system", "mixer", "liveactivities"]
    static let developerExtras = ["aiagents", "codehosting", "commandbar", "scratchpad", "utilities", "homebrew", "snippets"]
    static var developer: [String] { essentials + developerExtras }
    /// Modules that switch on hardware (camera light) are never part of "everything".
    static let excludedFromEverything: Set<String> = ["camera"]
    static var everything: [String] { ModuleRegistry.shared.all.map(\.id).filter { !excludedFromEverything.contains($0) } }
}

// MARK: - Registry

@MainActor
final class ModuleRegistry: ObservableObject {
    static let shared = ModuleRegistry()

    let all: [NotchModule]
    @Published private(set) var enabledIDs: Set<String>
    @Published var tabOrder: [String]

    private let enabledKey = "core.enabledModules"
    private let orderKey = "core.tabOrder"
    private var started: Set<String> = []

    private init() {
        all = ModuleList.make()
        let ids = all.map { $0.id }
        if let saved = UserDefaults.standard.array(forKey: enabledKey) as? [String] {
            enabledIDs = Set(saved).intersection(ids)
        } else {
            // First launch: a calm starter set. Everything else is one toggle away in Features.
            let starter = Set(ModulePresets.essentials)
            enabledIDs = Set(all.filter { starter.contains($0.id) && $0.defaultEnabled }.map { $0.id })
        }
        tabOrder = TabOrdering.merge(saved: UserDefaults.standard.array(forKey: orderKey) as? [String] ?? [], all: TabOrdering.preferring(Self.defaultTabOrder, in: ids))
        // One-time move to the new default tab bar order (other tabs keep their relative order after it).
        if !UserDefaults.standard.bool(forKey: "core.tabOrderMigrated.v2") {
            tabOrder = TabOrdering.preferring(Self.defaultTabOrder, in: tabOrder)
            UserDefaults.standard.set(tabOrder, forKey: orderKey)
            UserDefaults.standard.set(true, forKey: "core.tabOrderMigrated.v2")
        }
        // New tabs added later land right after their predecessor in the default order (not at the end).
        if !UserDefaults.standard.bool(forKey: "core.tabOrderAIUsage.v1") {
            let saved = UserDefaults.standard.array(forKey: orderKey) as? [String] ?? []
            if !saved.isEmpty, !saved.contains("aiusage"), let i = tabOrder.firstIndex(of: "aiusage") {
                tabOrder.remove(at: i)
                let after = (tabOrder.firstIndex(of: "aiagents") ?? tabOrder.count - 1) + 1
                tabOrder.insert("aiusage", at: min(after, tabOrder.count))
                UserDefaults.standard.set(tabOrder, forKey: orderKey)
            }
            UserDefaults.standard.set(true, forKey: "core.tabOrderAIUsage.v1")
        }
        contentObserver = NotificationCenter.default.addObserver(forName: .notchTabContentChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.objectWillChange.send() }
        }
    }

    private var contentObserver: NSObjectProtocol?

    /// Tab is currently hidden because it has nothing to show (setting on, never Dashboard).
    func isTabHidden(_ m: NotchModule) -> Bool {
        AppSettings.shared.hideEmptyTabs && m.id != "dashboard" && m.tabIsEmpty
    }

    /// The floating tab bar shows at most this many tabs (in order); the rest live in "…".
    static let maxBarTabs = 12
    static let defaultTabOrder = ["dashboard", "battery", "weather", "calendar", "timer", "shelf", "screentime",
                                  "wellbeing", "media", "tasks", "hud", "aiagents", "aiusage"]

    /// Moves a tab to `index` within the visible tab list (used to pin tabs into the bar).
    func moveVisibleTab(_ id: String, to index: Int) {
        guard let from = tabs.firstIndex(where: { $0.id == id }) else { return }
        let to = min(max(0, index), tabs.count)
        moveVisibleTabs(from: IndexSet(integer: from), to: to > from ? to + 1 : to)
    }

    func startEnabled() {
        for m in all where enabledIDs.contains(m.id) && !started.contains(m.id) { started.insert(m.id); m.start() }
    }

    /// Stops every running module (app quit): timers, hotkeys and live activities go away cleanly.
    func stopAll() {
        for m in all where started.contains(m.id) { m.stop() }
        started.removeAll()
    }

    func isEnabled(_ id: String) -> Bool { enabledIDs.contains(id) }

    func setEnabled(_ id: String, _ on: Bool) {
        guard let m = module(id), on != isEnabled(id) else { return }
        if on {
            enabledIDs.insert(id)
            if started.insert(id).inserted { m.start() }
        } else {
            enabledIDs.remove(id)
            if started.remove(id) != nil { m.stop() }
            ModuleWindow.closeDisabled()
        }
        UserDefaults.standard.set(Array(enabledIDs).sorted(), forKey: enabledKey)
    }

    /// Enables exactly `ids` (presets, onboarding).
    func apply(preset ids: [String]) {
        let wanted = Set(ids)
        for m in all { setEnabled(m.id, wanted.contains(m.id)) }
    }

    /// Re-read enabled features and tab order from UserDefaults (after a settings import).
    func reloadFromDefaults() {
        let ids = all.map { $0.id }
        if let saved = UserDefaults.standard.array(forKey: enabledKey) as? [String] {
            let wanted = Set(saved).intersection(ids)
            for m in all where wanted.contains(m.id) != isEnabled(m.id) { setEnabled(m.id, wanted.contains(m.id)) }
        }
        tabOrder = TabOrdering.merge(saved: UserDefaults.standard.array(forKey: orderKey) as? [String] ?? [], all: TabOrdering.preferring(Self.defaultTabOrder, in: ids))
    }

    func module(_ id: String) -> NotchModule? { all.first { $0.id == id } }

    var enabled: [NotchModule] { all.filter { enabledIDs.contains($0.id) } }

    var tabs: [NotchModule] {
        tabOrder.compactMap { id in module(id) }.filter { $0.hasNotchTab && isEnabled($0.id) }
    }

    func moveTab(from: IndexSet, to: Int) {
        tabOrder.move(fromOffsets: from, toOffset: to)
        UserDefaults.standard.set(tabOrder, forKey: orderKey)
    }

    /// Moves within the visible (installed, tabbed) subset, leaving hidden modules in place.
    func moveVisibleTabs(from: IndexSet, to: Int) {
        tabOrder = TabOrdering.moveVisible(order: tabOrder, isVisible: { [self] id in
            module(id).map { $0.hasNotchTab && isEnabled(id) } ?? false
        }, from: from, to: to)
        UserDefaults.standard.set(tabOrder, forKey: orderKey)
    }

    func resetTabOrder() {
        tabOrder = TabOrdering.preferring(Self.defaultTabOrder, in: all.map(\.id))
        UserDefaults.standard.removeObject(forKey: orderKey)
    }

    var dropZones: [NotchDropZoneProvider] {
        enabled.compactMap { $0 as? NotchDropZoneProvider }.sorted { $0.dropZoneOrder < $1.dropZoneOrder }
    }

    var allQuickActions: [QuickAction] { enabled.flatMap { $0.quickActions() } }
}

/// Small helper for module preferences: Pref("media", "showLyrics").
func prefKey(_ module: String, _ key: String) -> String { "module.\(module).\(key)" }
