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
        .onTapGesture {
            if vm.state == .collapsed { vm.expand() }
        }
        .animation(.notchSpring, value: vm.state)
        .animation(.notchSpring, value: vm.selectedTab)
        .animation(.notchSpring, value: vm.activity?.id)
    }

    @ViewBuilder private var content: some View {
        switch vm.state {
        case .collapsed: CollapsedView(vm: vm)
        case .expanded: ExpandedView(vm: vm).transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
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

    private var header: some View {
        // Tabs fill the space left of the camera housing first, then continue right of it.
        let side = (vm.expandedSize.width - vm.notchSize.width - 8) / 2 - 12
        let perSide = max(1, Int(side / 28))
        let tabs = vm.tabs
        let left = Array(tabs.prefix(perSide))
        let right = Array(tabs.dropFirst(perSide).prefix(max(0, perSide - 2)))
        let overflow = Array(tabs.dropFirst(perSide + right.count))
        return HStack(spacing: 4) {
            HStack(spacing: 2) {
                ForEach(left, id: \.id) { m in TabButton(module: m, selected: vm.currentModule?.id == m.id) { vm.select(m.id) } }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Color.clear.frame(width: vm.notchSize.width + 8)
            HStack(spacing: 2) {
                ForEach(right, id: \.id) { m in TabButton(module: m, selected: vm.currentModule?.id == m.id) { vm.select(m.id) } }
                if !overflow.isEmpty {
                    Menu {
                        ForEach(overflow, id: \.id) { m in Button { vm.select(m.id) } label: { Label(m.title, systemImage: m.symbol) } }
                    } label: {
                        Image(systemName: "ellipsis").font(.system(size: 12, weight: .semibold)).frame(width: 26, height: 22)
                            .background(Capsule().fill(overflow.contains { $0.id == vm.currentModule?.id } ? Theme.accent.opacity(0.35) : .clear))
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                }
                Spacer(minLength: 0)
                if right.isEmpty {
                    Text(vm.currentModule?.title ?? "").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.secondary).lineLimit(1)
                }
                if let m = vm.currentModule {
                    NotchIconButton(symbol: "macwindow", size: 22, help: "Open in window") { ModuleWindow.toggle(m) }
                }
                NotchIconButton(symbol: vm.pinned ? "pin.fill" : "pin", size: 22, help: "Keep open", tint: vm.pinned ? Theme.accent : .white) { vm.pinned.toggle() }
                NotchIconButton(symbol: "gearshape.fill", size: 22, help: "Settings") { SettingsWindow.show(module: vm.currentModule?.id) }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .padding(.top, 2)
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Text("Nothing installed yet").font(.headline)
            Button("Open Features") { SettingsWindow.show(module: nil) }.buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct TabButton: View {
    let module: NotchModule
    let selected: Bool
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Image(systemName: module.symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(selected ? Color.black : (hover ? .white : Theme.secondary))
                .frame(width: 26, height: 22)
                .background(Capsule().fill(selected ? Theme.accent : (hover ? Theme.cardHover : .clear)))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(module.title)
    }
}

// MARK: - Drop

struct DropView: View {
    @ObservedObject var vm: NotchViewModel
    var body: some View {
        VStack(spacing: 8) {
            Color.clear.frame(height: vm.notchSize.height - 6)
            HStack(spacing: 10) {
                ForEach(ModuleRegistry.shared.dropZones, id: \.id) { z in z.dropZoneView() }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 14)
        }
    }
}
