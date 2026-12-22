import SwiftUI

struct NotchRootView: View {
    @ObservedObject var vm: NotchViewModel
    @ObservedObject var settings = AppSettings.shared
    @ObservedObject var overlay = NotchOverlay.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: NotchViewModel.tabBarGap) {
            island
            if vm.state == .expanded {
                NotchTabBar(vm: vm)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: -10)).combined(with: .scale(scale: 0.97, anchor: .top)))
            }
            Spacer(minLength: 0)
        }
        .frame(width: NotchWindowController.canvas.width, height: NotchWindowController.canvas.height, alignment: .top)
        .notchStyle()
        .animation(.notchSpring, value: vm.state)
        .animation(.notchSpring, value: vm.selectedTab)
        .animation(.notchSpring, value: vm.activity?.id)
        .animation(.notchSpring, value: vm.stripHover)
        .animation(.notchSpring, value: vm.state == .collapsed && vm.hovering)
        .onChange(of: vm.activity?.hoverTrailing != nil) { _, has in if !has, vm.stripHover { vm.stripHover = false } }
        .onChange(of: vm.activity?.id) { _, _ in if vm.activity?.hoverTrailing == nil, vm.stripHover { vm.stripHover = false } }
    }

    private var isOpen: Bool { vm.state != .collapsed }
    private var stripControls: Bool { vm.state == .collapsed && vm.stripHover && vm.activity?.hoverTrailing != nil }

    private var island: some View {
        let s = vm.size
        let top: CGFloat = isOpen ? 14 : 6
        let bottom: CGFloat = isOpen ? 30 : (vm.activity?.below != nil ? 16 : 10)
        let shape = NotchShape(topRadius: top, bottomRadius: bottom)
        return ZStack(alignment: .top) {
            NotchPanelBackground(open: isOpen).clipShape(shape)
            content
                .padding(.horizontal, top)
                .clipShape(shape)
            if isOpen {
                shape.stroke(Color.white.opacity(0.07), lineWidth: 0.5).allowsHitTesting(false)
            }
        }
        .frame(width: s.width + top * 2, height: s.height)
        .shadow(color: .black.opacity(isOpen ? 0.5 : 0), radius: 22, y: 10)
        .contentShape(shape)
        // Only the collapsed island is one big tap target; when open (or showing inline controls) taps belong to the content.
        .gesture(TapGesture().onEnded { if vm.state == .collapsed && !vm.stripHover { vm.expand() } },
                 including: isOpen || stripControls ? .subviews : .all)
        .accessibilityElement(children: isOpen || stripControls ? .contain : .ignore)
        .accessibilityLabel(isOpen ? "Better Notch" : "Better Notch, collapsed")
        .accessibilityAddTraits(isOpen ? [] : .isButton)
        .accessibilityAction { if vm.state == .collapsed { vm.expand() } }
    }

    @ViewBuilder private var content: some View {
        switch vm.state {
        case .collapsed: CollapsedView(vm: vm)
        case .expanded: ExpandedView(vm: vm).transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
        case .dropping: DropView(vm: vm).transition(.opacity)
        case .overlay:
            VStack(spacing: 0) {
                Color.clear.frame(height: vm.notchSize.height)
                overlay.item?.view.padding(.top, 4)
            }
            .transition(.opacity)
        }
    }
}

/// Pure black where it meets the bezel; the bottom ~35% eases to 78% black over a behind-window
/// blur so the wallpaper tint shows through.
struct NotchPanelBackground: View {
    let open: Bool
    var body: some View {
        ZStack {
            if open { NotchBlurView().transition(.opacity) }
            LinearGradient(stops: [
                .init(color: .black, location: 0),
                .init(color: .black, location: 0.65),
                .init(color: .black.opacity(open ? 0.78 : 1), location: 1),
            ], startPoint: .top, endPoint: .bottom)
        }
        .allowsHitTesting(false)
    }
}

/// Dark behind-window blur (shows the desktop/wallpaper under the notch, blurred).
struct NotchBlurView: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = material
        v.blendingMode = .behindWindow
        v.state = .active
        v.isEmphasized = false
        v.appearance = NSAppearance(named: .darkAqua)
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) { v.material = material }
}

// MARK: - Collapsed

struct CollapsedView: View {
    @ObservedObject var vm: NotchViewModel
    var body: some View {
        if let a = vm.activity {
            let side = max(0, (vm.size.width - vm.notchSize.width) / 2)
            let controls = vm.stripHover ? a.hoverTrailing : nil
            // Sides are hard-capped (78pt, 100pt with inline controls), single line, truncated and clipped,
            // so an activity can never spill long text across the menu bar.
            let cap = min(max(0, side - 8), controls != nil ? NotchViewModel.hoverSideWidth : NotchViewModel.sideWidth)
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    a.leading
                        .lineLimit(1).truncationMode(.tail)
                        .frame(width: cap, alignment: .leading)
                        .clipped()
                        .padding(.leading, max(0, side - cap))
                    Spacer(minLength: vm.notchSize.width)
                    Group {
                        if let controls { controls.transition(.opacity) } else { a.trailing.transition(.opacity) }
                    }
                    .lineLimit(1).truncationMode(.tail)
                    .frame(width: cap, alignment: .trailing)
                    .clipped()
                    .padding(.trailing, max(0, side - cap))
                }
                .frame(height: vm.notchSize.height)
                if let b = a.below { b.frame(height: NotchViewModel.belowHeight).padding(.horizontal, 10) }
            }
            .transition(.opacity)
        } else {
            Color.clear
        }
    }
}

// MARK: - Expanded

struct ExpandedView: View {
    @ObservedObject var vm: NotchViewModel
    @ObservedObject var registry = ModuleRegistry.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let cs = vm.contentSize
        HStack(alignment: .top, spacing: 0) {
            moduleContent
                .frame(width: cs.width, height: cs.height, alignment: .top)
                .padding(.leading, NotchViewModel.contentLeading)
            Spacer(minLength: NotchViewModel.railGap)
            NotchSideRail(vm: vm, height: cs.height)
                .frame(width: NotchViewModel.railWidth, height: cs.height, alignment: .top)
                .padding(.trailing, NotchViewModel.railTrailing)
        }
        .padding(.top, vm.contentTop)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    @ViewBuilder private var moduleContent: some View {
        let dx: CGFloat = reduceMotion ? 0 : 16 * vm.tabDirection
        ZStack(alignment: .top) {
            if let m = vm.currentModule {
                m.notchView()
                    .id(m.id)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .transition(.asymmetric(insertion: .opacity.combined(with: .offset(x: dx)),
                                            removal: .opacity.combined(with: .offset(x: -dx))))
            } else {
                emptyState
            }
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 0) {
            NotchHeader("Better Notch")
            VStack(spacing: 6) {
                Image(systemName: "square.grid.2x2").font(.system(size: 20, weight: .semibold)).foregroundStyle(Theme.accent)
                Text(registry.enabled.isEmpty ? "No features installed" : "No notch tabs installed").font(.system(size: 13, weight: .semibold))
                Text("Pick the tools you want in Features. Anything off never runs.")
                    .font(.system(size: 11)).foregroundStyle(Theme.secondary)
                NotchPillButton(title: "Open Features", symbol: "square.grid.2x2") { SettingsWindow.show(page: "features") }
                    .padding(.top, 2)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

// MARK: - Right rail (quick switch to neighbouring tabs + collapse)

struct NotchSideRail: View {
    @ObservedObject var vm: NotchViewModel
    let height: CGFloat

    static let pitch: CGFloat = 22
    /// The first rail icon sits below the module's header row.
    static let topInset: CGFloat = 26
    static let collapseArea: CGFloat = 30

    var body: some View {
        let tabs = vm.tabs
        let currentID = vm.currentModule?.id
        let room = max(0, height - Self.topInset - Self.collapseArea)
        let count = min(tabs.count, max(0, Int(room / Self.pitch)))
        let idx = tabs.firstIndex { $0.id == currentID } ?? 0
        let start = min(max(0, idx - count / 2), max(0, tabs.count - count))
        let slice = Array(tabs[start..<min(tabs.count, start + count)])
        VStack(spacing: 0) {
            Color.clear.frame(height: Self.topInset)
            VStack(spacing: 0) {
                ForEach(slice, id: \.id) { m in
                    NotchRailButton(module: m, selected: m.id == currentID) { vm.select(m.id) }
                }
            }
            Spacer(minLength: 0)
            NotchIconButton(symbol: "arrow.down.right.and.arrow.up.left", size: 22, help: "Collapse") { vm.collapse() }
                .padding(.bottom, 2)
        }
        .frame(height: height)
    }
}

private struct NotchRailButton: View {
    let module: NotchModule
    let selected: Bool
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Image(systemName: module.symbol)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(selected ? Color.white : (hover ? Color.white.opacity(0.85) : Theme.tertiary))
                .frame(width: NotchViewModel.railWidth, height: NotchSideRail.pitch)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(module.title)
        .accessibilityLabel(module.title)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

// MARK: - Floating tab bar (detached capsule under the panel)

struct NotchTabBar: View {
    @ObservedObject var vm: NotchViewModel
    @ObservedObject var settings = AppSettings.shared

    var body: some View {
        let button: CGFloat = settings.compactTabs ? 22 : 24
        let tabs = vm.tabs
        let currentID = vm.currentModule?.id
        // At most 12 tabs (fewer if the panel is very narrow); the rest live in "…".
        let room = Int(((vm.expandedSize.width - 60 - 2 * button) / (button + 4)).rounded(.down))
        let capacity = max(1, min(ModuleRegistry.maxBarTabs, room))
        let visible = Self.visibleTabs(tabs, capacity: capacity, currentID: currentID)
        let visibleIDs = Set(visible.map(\.id))
        let overflow = tabs.filter { !visibleIDs.contains($0.id) }

        HStack(spacing: 4) {
            ForEach(visible, id: \.id) { m in
                NotchTabBarButton(symbol: m.symbol, title: m.title, selected: m.id == currentID, size: button) { vm.select(m.id) }
            }
            if !overflow.isEmpty {
                Menu {
                    ForEach(overflow, id: \.id) { m in
                        Button { vm.select(m.id) } label: { Label(m.title, systemImage: m.symbol) }
                    }
                    Divider()
                    Button("Choose Tabs in the Bar…") { SettingsWindow.show(page: "tabs") }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Theme.secondary)
                        .frame(width: button, height: button)
                        .contentShape(Circle())
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("More tabs")
                .accessibilityLabel("More tabs, \(overflow.count) more")
            }
            NotchTabBarButton(symbol: "gearshape.fill", title: "Settings", selected: false, size: button) {
                SettingsWindow.show(module: vm.currentModule?.id)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: NotchViewModel.tabBarHeight)
        .background(
            ZStack {
                NotchBlurView()
                Color.black.opacity(0.72)
            }
            .clipShape(Capsule())
        )
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.09), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.4), radius: 12, y: 5)
        .contentShape(Capsule())
        .contextMenu { contextMenu }
        .fixedSize()
        .background(GeometryReader { g in
            Color.clear
                .onAppear { vm.tabBarWidth = g.size.width }
                .onChange(of: g.size.width) { _, w in vm.tabBarWidth = w }
        })
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Notch tabs")
    }

    /// Right-click on the bar: keep open, open the current tab in a window, tab choice, settings.
    @ViewBuilder private var contextMenu: some View {
        Button(vm.pinned ? "Stop Keeping Open" : "Keep Open") { vm.pinned.toggle() }
        if let m = vm.currentModule {
            Button(ModuleWindow.isOpen(m.id) ? "Close \(m.title) Window" : "Open \(m.title) in a Window") { ModuleWindow.toggle(m) }
        }
        Divider()
        Button("Choose Tabs in the Bar…") { SettingsWindow.show(page: "tabs") }
        Button("Settings…") { SettingsWindow.show(module: vm.currentModule?.id) }
    }

    /// First `capacity` tabs in order; if the selected tab would be hidden it takes the last slot.
    static func visibleTabs(_ tabs: [NotchModule], capacity: Int, currentID: String?) -> [NotchModule] {
        guard tabs.count > capacity else { return tabs }
        var v = Array(tabs.prefix(capacity))
        if let id = currentID, !v.contains(where: { $0.id == id }), let cur = tabs.first(where: { $0.id == id }), !v.isEmpty {
            v[v.count - 1] = cur
        }
        return v
    }
}

private struct NotchTabBarButton: View {
    let symbol: String
    let title: String
    let selected: Bool
    let size: CGFloat
    let action: () -> Void
    @State private var hover = false
    @State private var showTip = false
    @State private var tipTask: Task<Void, Never>?

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size < 24 ? 11 : 12.5, weight: .medium))
                .foregroundStyle(selected ? Color.white : (hover ? Color.white.opacity(0.9) : Theme.secondary))
                .frame(width: size, height: size)
                .background(Circle().fill(selected ? Color.white.opacity(0.16) : (hover ? Color.white.opacity(0.07) : .clear)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { h in
            hover = h
            tipTask?.cancel()
            if h {
                tipTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 450_000_000)
                    if !Task.isCancelled { showTip = true }
                }
            } else {
                showTip = false
            }
        }
        .onDisappear { tipTask?.cancel() }
        .overlay(alignment: .bottom) {
            if showTip {
                Text(title)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8).frame(height: 20)
                    .background(Capsule().fill(Color.black.opacity(0.9)))
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.1), lineWidth: 0.5))
                    .fixedSize()
                    .offset(y: size / 2 + 22)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.12), value: showTip)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

// MARK: - Drop

struct DropView: View {
    @ObservedObject var vm: NotchViewModel
    var body: some View {
        VStack(spacing: 8) {
            Color.clear.frame(height: max(0, vm.notchSize.height - 6))
            let zones = ModuleRegistry.shared.dropZones
            if zones.isEmpty {
                Text("No drop targets installed").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 10) {
                    ForEach(zones, id: \.id) { z in z.dropZoneView() }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 14)
            }
        }
    }
}
