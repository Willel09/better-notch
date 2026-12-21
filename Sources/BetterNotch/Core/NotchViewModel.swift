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

    var tabs: [NotchModule] { ModuleRegistry.shared.tabs }

    var currentModule: NotchModule? {
        tabs.first { $0.id == selectedTab } ?? tabs.first
    }

    var activity: LiveActivity? {
        AppSettings.shared.showLiveActivities ? LiveActivityCenter.shared.current : nil
    }

    // MARK: sizes

    static let sideWidth: CGFloat = 78
    static let belowHeight: CGFloat = 30

    var collapsedSize: CGSize {
        guard let a = activity else { return notchSize }
        return CGSize(width: notchSize.width + Self.sideWidth * 2,
                      height: notchSize.height + (a.below != nil ? Self.belowHeight : 0))
    }

    /// Largest island that fits the transparent canvas (and the screen).
    private var maxIslandSize: CGSize {
        CGSize(width: min(NotchWindowController.canvas.width, screen.frame.width) - 32,
               height: min(NotchWindowController.canvas.height, screen.frame.height * 0.6) - 24)
    }

    private func clamp(_ s: CGSize) -> CGSize {
        let m = maxIslandSize
        return CGSize(width: min(s.width, m.width), height: min(s.height, m.height))
    }

    var expandedSize: CGSize {
        let content = min(max(currentModule?.preferredHeight ?? 150, 40), 360)
        let h = notchSize.height + 10 + content + 14
        return clamp(CGSize(width: max(CGFloat(AppSettings.shared.expandedWidth), notchSize.width + 260), height: h))
    }

    var dropSize: CGSize { clamp(CGSize(width: max(CGFloat(AppSettings.shared.expandedWidth), 560), height: notchSize.height + 150)) }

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
        let s = size
        let extra: CGFloat = state == .collapsed ? 10 : 0 // forgiving hover zone around a small notch
        return CGRect(x: screen.frame.midX - s.width / 2 - extra, y: screen.frame.maxY - s.height - extra,
                      width: s.width + extra * 2, height: s.height + extra + 1)
    }

    // MARK: actions

    func expand() {
        guard state == .collapsed else { return }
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
