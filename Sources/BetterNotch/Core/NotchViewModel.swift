import AppKit
import SwiftUI
import Combine

enum NotchState: Equatable { case collapsed, expanded, dropping, overlay }

/// Generic API for modules that need to take over the notch for a moment
/// (Window Snap tiles while dragging a window, Pomodoro done overlay …).
@MainActor
final class NotchOverlay: ObservableObject {
    static let shared = NotchOverlay()
    struct Item { let id: String; let view: AnyView; let size: CGSize }
    @Published private(set) var item: Item?
    func present(id: String, size: CGSize, _ view: AnyView) { item = Item(id: id, view: view, size: size) }
    func dismiss(id: String) { if item?.id == id { item = nil } }
}

@MainActor
final class NotchViewModel: ObservableObject {
    let screen: NSScreen
    @Published var state: NotchState = .collapsed
    @Published var hovering = false
    /// Pinned = stays open when the pointer leaves (pin button).
    @Published var pinned = false
    /// Opened programmatically (hotkey, Notch.open, onboarding): stays open until the pointer has
    /// visited the island and left again, or the user clicks elsewhere / presses Esc.
    var holdOpenUntilVisited = false
    @Published var selectedTab: String

    let notchSize: CGSize
    let hasPhysicalNotch: Bool

    private var bag = Set<AnyCancellable>()
    private var stateBeforeOverlay: NotchState = .collapsed

    init(screen: NSScreen) {
        self.screen = screen
        hasPhysicalNotch = screen.safeAreaInsets.top > 0
        if hasPhysicalNotch, let l = screen.auxiliaryTopLeftArea, let r = screen.auxiliaryTopRightArea {
            notchSize = CGSize(width: screen.frame.width - l.width - r.width, height: screen.safeAreaInsets.top)
        } else {
            let menuBar = max(24, screen.frame.maxY - screen.visibleFrame.maxY)
            notchSize = CGSize(width: AppSettings.shared.simulatedNotchWidth, height: menuBar)
        }
        selectedTab = AppSettings.shared.lastTab
        // Re-render when tabs or live activities change.
        ModuleRegistry.shared.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &bag)
        LiveActivityCenter.shared.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &bag)
        NotchOverlay.shared.$item.sink { [weak self] item in
            guard let self else { return }
            withAnimation(.notchSpring) {
                if item != nil {
                    if self.state != .overlay { self.stateBeforeOverlay = self.state == .expanded && self.pinned ? .expanded : .collapsed }
                    self.state = .overlay
                } else if self.state == .overlay {
                    self.state = self.stateBeforeOverlay
                }
            }
        }.store(in: &bag)
    }

    /// Every installed tab, including empty ones.
    var allTabs: [NotchModule] { ModuleRegistry.shared.tabs }

    /// Tabs shown in the bar / rail / ⌃⇥: empty tabs are skipped, except the open one
    /// (it stays until the user switches or closes, so nothing jumps).
    var tabs: [NotchModule] {
        let r = ModuleRegistry.shared
        return allTabs.filter { $0.id == selectedTab || !r.isTabHidden($0) }
    }

    var currentModule: NotchModule? {
        allTabs.first { $0.id == selectedTab } ?? tabs.first
    }

    var activity: LiveActivity? {
        guard AppSettings.shared.showLiveActivities else { return nil }
        if !hasPhysicalNotch && !AppSettings.shared.noNotchLivePill { return nil }
        return LiveActivityCenter.shared.current
    }

    /// No hardware notch and nothing to show: the collapsed island is fully transparent and click-through.
    var collapsedInvisible: Bool { !hasPhysicalNotch && state == .collapsed && activity == nil }

    /// Top-centre strip of a notch-less display where swipe / hover / click open the panel.
    var triggerRect: CGRect {
        let f = screen.frame
        let menuBar = max(8, f.maxY - screen.visibleFrame.maxY)
        let w = expandedSize.width
        return CGRect(x: f.midX - w / 2, y: f.maxY - menuBar, width: w, height: menuBar + 1)
    }

    // MARK: sizes

    static let sideWidth: CGFloat = 78
    /// Side width while the pointer rests on a strip that offers inline controls.
    static let hoverSideWidth: CGFloat = 100
    static let belowHeight: CGFloat = 30

    // Expanded panel layout. Modules get `contentSize`:
    //   width  = panel width − contentLeading − railGap − railWidth − railTrailing  (= panel − 50)
    //   height = clamp(module.preferredHeight, 90…300); re-read on `.notchTabContentChanged`, animated
    static let contentLeading: CGFloat = 16
    static let railWidth: CGFloat = 22
    static let railGap: CGFloat = 6
    static let railTrailing: CGFloat = 6
    static let contentBottom: CGFloat = 12
    static let maxContentHeight: CGFloat = 300
    static let minContentHeight: CGFloat = 90
    static let tabBarGap: CGFloat = 10
    static let tabBarHeight: CGFloat = 30

    /// Pointer is on the right side of a collapsed strip that has `hoverTrailing` controls.
    @Published var stripHover = false
    /// +1 when the last tab switch went right, −1 when it went left (slide direction).
    @Published private(set) var tabDirection: CGFloat = 1

    /// Top inset of module content: their header row (24pt) sits centred in the notch band.
    var contentTop: CGFloat { max(4, ((notchSize.height - 24) / 2).rounded()) }

    var collapsedSize: CGSize {
        guard let a = activity else {
            // Notch-less display: nothing at all (zero height) so the panel grows down from the bezel.
            return hasPhysicalNotch ? notchSize : CGSize(width: notchSize.width, height: 0)
        }
        let side: CGFloat
        if stripHover, a.hoverTrailing != nil { side = Self.hoverSideWidth }
        else if hovering { side = Self.sideWidth + 6 }
        else { side = Self.sideWidth }
        return CGSize(width: notchSize.width + side * 2,
                      height: notchSize.height + (a.below != nil ? Self.belowHeight : 0))
    }

    /// Largest island that fits the transparent canvas (and the screen), leaving room for the tab bar.
    private var maxIslandSize: CGSize {
        CGSize(width: min(NotchWindowController.canvas.width, screen.frame.width) - 32,
               height: min(NotchWindowController.canvas.height - Self.tabBarGap - Self.tabBarHeight - 40, screen.frame.height * 0.6))
    }

    private func clamp(_ s: CGSize) -> CGSize {
        let m = maxIslandSize
        return CGSize(width: min(s.width, m.width), height: min(s.height, m.height))
    }

    var contentHeight: CGFloat { min(max(currentModule?.preferredHeight ?? 150, Self.minContentHeight), Self.maxContentHeight) }

    var expandedSize: CGSize {
        let h = contentTop + contentHeight + Self.contentBottom
        return clamp(CGSize(width: max(AppSettings.shared.panelWidth(for: screen), notchSize.width + 300), height: h))
    }

    /// The exact frame a module's `notchView()` gets inside the open panel.
    var contentSize: CGSize {
        let s = expandedSize
        return CGSize(width: s.width - Self.contentLeading - Self.railGap - Self.railWidth - Self.railTrailing,
                      height: max(0, s.height - contentTop - Self.contentBottom))
    }

    var dropSize: CGSize { clamp(CGSize(width: max(AppSettings.shared.panelWidth(for: screen), 560), height: notchSize.height + 150)) }

    var size: CGSize {
        switch state {
        case .collapsed: return collapsedSize
        case .expanded: return expandedSize
        case .dropping: return dropSize
        case .overlay:
            let s = NotchOverlay.shared.item?.size ?? .zero
            return clamp(CGSize(width: max(s.width, notchSize.width + 40), height: notchSize.height + s.height + 12))
        }
    }

    /// Island rect in screen coordinates (for hit testing).
    var islandRect: CGRect {
        if collapsedInvisible {
            let s = AppSettings.shared
            return s.noNotchHoverOpen || s.noNotchClickOpen ? triggerRect : .null
        }
        let s = size
        let extra: CGFloat = state == .collapsed ? 10 : 0 // forgiving hover zone around a small notch
        return CGRect(x: screen.frame.midX - s.width / 2 - extra, y: screen.frame.maxY - s.height - extra,
                      width: s.width + extra * 2, height: s.height + extra + 1)
    }

    /// Measured width of the floating tab bar capsule (set by the view; 0 until first layout).
    var tabBarWidth: CGFloat = 0

    /// Floating tab bar under the open panel, capsule-wide, including the gap above it
    /// (so moving from the panel to the bar never closes the notch). nil when not shown.
    var tabBarRect: CGRect? {
        guard state == .expanded else { return nil }
        let w = tabBarWidth > 0 ? tabBarWidth : expandedSize.width - 40
        let panelBottom = screen.frame.maxY - expandedSize.height
        return CGRect(x: screen.frame.midX - w / 2, y: panelBottom - Self.tabBarGap - Self.tabBarHeight - 1,
                      width: w, height: Self.tabBarGap + Self.tabBarHeight + 1)
    }

    /// Everything that belongs to the notch UI for hit testing: the island plus the tab bar.
    func contains(_ p: CGPoint) -> Bool {
        islandRect.contains(p) || (tabBarRect?.contains(p) ?? false)
    }

    /// Right side of the collapsed strip, where inline `hoverTrailing` controls live.
    func isInStripControls(_ p: CGPoint) -> Bool {
        guard state == .collapsed, let a = activity, a.hoverTrailing != nil else { return false }
        let r = islandRect
        return r.contains(p) && p.x >= screen.frame.midX + notchSize.width / 2 - 6 && p.y >= screen.frame.maxY - notchSize.height - 2
    }

    // MARK: actions

    /// - Parameter keepSelection: true for explicit opens (`Notch.open(tab:)`); otherwise an open tab
    ///   that became empty while the notch was closed is swapped for the first tab with content.
    func expand(keepSelection: Bool = false) {
        guard state == .collapsed else { return }
        stripHover = false
        if !keepSelection, let m = currentModule, ModuleRegistry.shared.isTabHidden(m),
           let next = allTabs.first(where: { !ModuleRegistry.shared.isTabHidden($0) }) {
            selectedTab = next.id
        }
        if AppSettings.shared.haptics { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
        withAnimation(.notchSpring) { state = .expanded }
    }

    func collapse() {
        guard state != .collapsed, state != .overlay else { return }
        pinned = false
        holdOpenUntilVisited = false
        withAnimation(.notchSpring) { state = .collapsed }
    }

    func select(_ id: String) {
        guard id != selectedTab else { return }
        let t = tabs
        if let from = t.firstIndex(where: { $0.id == currentModule?.id }), let to = t.firstIndex(where: { $0.id == id }) {
            tabDirection = to >= from ? 1 : -1
        }
        withAnimation(.notchSpring) { selectedTab = id }
        AppSettings.shared.lastTab = id
    }

    /// Selects the neighbouring tab (arrow keys / ⌘[ ⌘]).
    func selectAdjacent(_ delta: Int) {
        let t = tabs
        guard !t.isEmpty else { return }
        let i = t.firstIndex { $0.id == currentModule?.id } ?? 0
        select(t[(i + delta + t.count) % t.count].id)
    }

    func beginDrop() {
        guard state != .dropping, !ModuleRegistry.shared.dropZones.isEmpty else { return }
        withAnimation(.notchSpring) { state = .dropping }
    }
}

extension Animation {
    /// The notch's open/close/tab spring. Becomes a short fade-like ease with Reduce Motion.
    static var notchSpring: Animation {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? .easeInOut(duration: 0.12)
            : .spring(response: 0.38, dampingFraction: 0.82)
    }
}
