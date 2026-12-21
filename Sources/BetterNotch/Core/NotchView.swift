import SwiftUI

struct NotchRootView: View {
    @ObservedObject var vm: NotchViewModel
    @ObservedObject var settings = AppSettings.shared
    @ObservedObject var overlay = NotchOverlay.shared

    var body: some View {
        VStack(spacing: 0) {
            island
            Spacer(minLength: 0)
        }
        .frame(width: NotchWindowController.canvas.width, height: NotchWindowController.canvas.height, alignment: .top)
        .notchStyle()
    }

    private var isOpen: Bool { vm.state != .collapsed }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var island: some View {
        let s = vm.size
        let top: CGFloat = isOpen ? 14 : 6
        let bottom: CGFloat = isOpen ? 26 : (vm.activity?.below != nil ? 16 : 10)
        return ZStack(alignment: .top) {
            NotchShape(topRadius: top, bottomRadius: bottom).fill(Color.black)
            content
                .padding(.horizontal, top)
                .clipShape(NotchShape(topRadius: top, bottomRadius: bottom))
        }
        .frame(width: s.width + top * 2, height: s.height)
        .shadow(color: .black.opacity(isOpen ? 0.45 : 0), radius: 18, y: 8)
        .contentShape(NotchShape(topRadius: top, bottomRadius: bottom))
        // Only the collapsed island is one big tap target; when open, taps belong to the content.
        .gesture(TapGesture().onEnded { if vm.state == .collapsed { vm.expand() } }, including: isOpen ? .subviews : .all)
        .accessibilityElement(children: isOpen ? .contain : .ignore)
        .accessibilityLabel(isOpen ? "Better Notch" : "Better Notch, collapsed")
        .accessibilityAddTraits(isOpen ? [] : .isButton)
        .accessibilityAction { if vm.state == .collapsed { vm.expand() } }
        .animation(.notchSpring, value: vm.state)
        .animation(.notchSpring, value: vm.selectedTab)
        .animation(.notchSpring, value: vm.activity?.id)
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

// MARK: - Collapsed

struct CollapsedView: View {
    @ObservedObject var vm: NotchViewModel
    var body: some View {
        if let a = vm.activity {
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    a.leading.frame(width: NotchViewModel.sideWidth, alignment: .leading).padding(.leading, 6)
                    Spacer(minLength: vm.notchSize.width - 12)
                    a.trailing.frame(width: NotchViewModel.sideWidth, alignment: .trailing).padding(.trailing, 6)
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

    var body: some View {
        VStack(spacing: 10) {
            header.frame(height: vm.notchSize.height)
            if let m = vm.currentModule {
                m.notchView()
                    .id(m.id)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 14)
                    .transition(.opacity)
            } else {
                emptyState
            }
        }
    }

    private static let controlSize: CGFloat = 22
    private static let controlSpacing: CGFloat = 4

    private var header: some View {
        // Tabs fill the space left of the camera housing first, then continue right of it;
        // whatever does not fit goes into the "…" menu.
        let tabWidth: CGFloat = AppSettings.shared.compactTabs ? 22 : 26
        let pitch = tabWidth + 2
        let side = (vm.expandedSize.width - vm.notchSize.width - 8) / 2 - 12
        let controls = CGFloat(vm.currentModule == nil ? 2 : 3) * (Self.controlSize + Self.controlSpacing)
        let tabs = vm.tabs
        let split = TabStripLayout.split(count: tabs.count, side: side, pitch: pitch, rightReserved: controls + 4, overflowWidth: 28)
        let left = Array(tabs.prefix(split.left))
        let right = Array(tabs.dropFirst(split.left).prefix(split.right))
        let overflow = Array(tabs.dropFirst(split.left + split.right))
        let currentID = vm.currentModule?.id
        let overflowSelected = overflow.contains { $0.id == currentID }
        return HStack(spacing: 4) {
            HStack(spacing: 2) {
                ForEach(left, id: \.id) { m in TabButton(module: m, selected: currentID == m.id, width: tabWidth) { vm.select(m.id) } }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Color.clear.frame(width: vm.notchSize.width + 8)
            HStack(spacing: Self.controlSpacing) {
                HStack(spacing: 2) {
                    ForEach(right, id: \.id) { m in TabButton(module: m, selected: currentID == m.id, width: tabWidth) { vm.select(m.id) } }
                    if !overflow.isEmpty {
                        Menu {
                            ForEach(overflow, id: \.id) { m in
                                Button { vm.select(m.id) } label: {
                                    Label(m.title, systemImage: currentID == m.id ? "checkmark" : m.symbol)
                                }
                            }
                        } label: {
                            Image(systemName: overflowSelected ? (vm.currentModule?.symbol ?? "ellipsis") : "ellipsis")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(overflowSelected ? Theme.onAccent : Theme.secondary)
                                .frame(width: 26, height: 22)
                                .background(Capsule().fill(overflowSelected ? Theme.accent : .clear))
                        }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .help(overflowSelected ? "\(vm.currentModule?.title ?? "") · More tabs" : "More tabs")
                        .accessibilityLabel("More tabs, \(overflow.count) more")
                    }
                }
                Spacer(minLength: 0)
                if right.isEmpty && overflow.isEmpty {
                    Text(vm.currentModule?.title ?? "").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.secondary).lineLimit(1)
                        .accessibilityAddTraits(.isHeader)
                }
                if let m = vm.currentModule {
                    let windowOpen = ModuleWindow.isOpen(m.id)
                    NotchIconButton(symbol: "macwindow", size: Self.controlSize,
                                    help: windowOpen ? "Close the \(m.title) window" : "Open \(m.title) in a window",
                                    tint: windowOpen ? Theme.accent : .white) { ModuleWindow.toggle(m) }
                }
                NotchIconButton(symbol: vm.pinned ? "pin.fill" : "pin", size: Self.controlSize, help: vm.pinned ? "Unpin (close when the pointer leaves)" : "Keep open",
                                tint: vm.pinned ? Theme.accent : .white) { vm.pinned.toggle() }
                    .accessibilityAddTraits(vm.pinned ? .isSelected : [])
                NotchIconButton(symbol: "gearshape.fill", size: Self.controlSize, help: "Settings") { SettingsWindow.show(module: vm.currentModule?.id) }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .padding(.top, 2)
    }

    private var emptyState: some View {
        VStack(spacing: 6) {
            Image(systemName: "square.grid.2x2").font(.system(size: 20, weight: .semibold)).foregroundStyle(Theme.accent)
            Text(registry.enabled.isEmpty ? "No features installed" : "No notch tabs installed").font(.system(size: 13, weight: .semibold))
            Text("Pick the tools you want in Features. Anything off never runs.")
                .font(.system(size: 11)).foregroundStyle(Theme.secondary)
            Button("Open Features") { SettingsWindow.show(page: "features") }
                .buttonStyle(.borderedProminent).controlSize(.small).padding(.top, 2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.bottom, 14)
    }
}

struct TabButton: View {
    let module: NotchModule
    let selected: Bool
    var width: CGFloat = 26
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Image(systemName: module.symbol)
                .font(.system(size: width < 26 ? 11 : 12, weight: .semibold))
                .foregroundStyle(selected ? Theme.onAccent : (hover ? .white : Theme.secondary))
                .frame(width: width, height: 22)
                .background(Capsule().fill(selected ? Theme.accent : (hover ? Theme.cardHover : .clear)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(module.title)
        .accessibilityLabel(module.title)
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
                .padding(.horizontal, 14)
                .padding(.bottom, 14)
            }
        }
    }
}
