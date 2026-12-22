import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Small modal confirmation for destructive actions.
@MainActor
enum DashConfirm {
    static func ask(_ message: String, detail: String, button: String) -> Bool {
        let a = NSAlert()
        a.messageText = message
        a.informativeText = detail
        a.alertStyle = .warning
        a.addButton(withTitle: button)
        a.addButton(withTitle: "Cancel")
        return a.runModal() == .alertFirstButtonReturn
    }
}

// MARK: - Notch tab

struct DashboardView: View {
    @ObservedObject var module: DashboardModule
    @ObservedObject private var registry = ModuleRegistry.shared
    @State private var showProfiles = false
    @State private var editing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 6) {
            DashHeaderBar(module: module, showProfiles: $showProfiles, editing: $editing, reduceMotion: reduceMotion)
            DashGrid(module: module, editing: editing)
                .blur(radius: showProfiles ? 6 : 0)
                .opacity(showProfiles ? 0.35 : 1)
                .allowsHitTesting(!showProfiles)
        }
        .overlay(alignment: .bottom) {
            if showProfiles {
                DashProfileBar(module: module) { withAnimation(reduceMotion ? nil : .spring(duration: 0.25)) { showProfiles = false } }
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                    .padding(.bottom, 4)
            }
        }
        .notchStyle()
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: module.activeID)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: editing)
    }
}

/// One or two rows of slots. Flat style: hairlines between widgets; cards style: rounded cards.
private struct DashGrid: View {
    @ObservedObject var module: DashboardModule
    let editing: Bool

    var body: some View {
        GeometryReader { g in
            let rows = module.resolvedRows()
            let flat = module.flat
            let gapW: CGFloat = flat ? 1 : 8
            let gapH: CGFloat = flat ? 9 : 8
            let rowH = max(0, (g.size.height - gapH * CGFloat(max(0, rows.count - 1))) / CGFloat(max(1, rows.count)))
            let unit = max(0, (g.size.width - gapW * CGFloat(DashboardModule.slotCount - 1)) / CGFloat(DashboardModule.slotCount))
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { r, row in
                    if r > 0 {
                        ZStack {
                            if flat { Rectangle().fill(Theme.divider).frame(height: 1).padding(.horizontal, 12) }
                        }
                        .frame(height: gapH)
                    }
                    HStack(spacing: 0) {
                        ForEach(Array(row.enumerated()), id: \.element.id) { i, res in
                            if i > 0 {
                                ZStack { if flat { Rectangle().fill(Theme.divider).frame(width: 1).padding(.vertical, 8) } }.frame(width: gapW)
                            }
                            DashSlotView(module: module, resolved: res, hideHeader: module.active.hideHeaders, editing: editing)
                                .frame(width: res.slot.wide ? unit * 2 + gapW : unit, height: rowH)
                        }
                    }
                    .frame(width: max(0, g.size.width), height: rowH, alignment: .leading)
                }
            }
        }
    }
}

// MARK: - Header

private struct DashHeaderBar: View {
    @ObservedObject var module: DashboardModule
    @Binding var showProfiles: Bool
    @Binding var editing: Bool
    var reduceMotion = false
    @ObservedObject private var registry = ModuleRegistry.shared

    var body: some View {
        NotchHeader("Dashboard") {
            NotchChip(module.active.name, symbol: module.active.symbol, tint: module.active.tint, chevron: true) {
                withAnimation(reduceMotion ? nil : .spring(duration: 0.25)) { showProfiles.toggle() }
            }
            .help("\(module.activeReason). Click to switch profile.")
            .accessibilityLabel("Profile \(module.active.name), switch profile")
            autoButton
        } trailing: {
            NotchIconButton(symbol: editing ? "checkmark" : "square.and.pencil", size: 22,
                            help: editing ? "Done editing" : "Edit widgets", tint: editing ? Theme.blue : .white) { editing.toggle() }
            NotchIconButton(symbol: "gearshape.fill", size: 22, help: "Dashboard settings") { SettingsWindow.show(module: "dashboard") }
            if module.showHeaderBar, registry.isEnabled("weather"), let w = registry.module("weather") as? WeatherModule {
                DashWeatherGlance(weather: w)
            }
            NotchIconButton(symbol: "arrow.clockwise", size: 22, help: "Refresh widgets") { refresh() }
        }
    }

    /// Bolt: lit while profiles switch automatically (schedule / Focus); click to pin or resume.
    private var autoButton: some View {
        let auto = !module.isManual
        return Button {
            if auto { module.select(module.activeID, pin: true) } else { module.clearManual() }
        } label: {
            Image(systemName: auto ? "bolt.fill" : "bolt.slash.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(auto ? Theme.yellow : Theme.tertiary)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(auto ? "Switching automatically (\(module.activeReason)). Click to keep \(module.active.name)."
                   : "\(module.active.name) is held (\(module.activeReason)). Click to switch automatically again.")
        .accessibilityLabel(auto ? "Automatic profile switching on" : "Automatic profile switching off")
        .contextMenu {
            if !module.actionNames.isEmpty {
                Section("Run shortcut") {
                    ForEach(module.actionNames, id: \.self) { n in Button(n) { MXShortcuts.shared.run(n) } }
                }
            }
            Button("Resume automatic switching") { module.clearManual() }.disabled(auto)
        }
    }

    private func refresh() {
        MXAppCatalog.shared.rescan(force: true)
        MXIconCache.invalidate()
        if !module.actionNames.isEmpty { MXShortcuts.shared.reload() }
        DashAgenda.shared.refresh(force: true)
        if registry.isEnabled("weather"), let w = registry.module("weather") as? WeatherModule { w.refresh() }
        module.evaluate()
        module.objectWillChange.send()
    }
}

private struct DashWeatherGlance: View {
    @ObservedObject var weather: WeatherModule
    @AppStorage(prefKey("weather", "fahrenheit")) private var fahrenheit = false
    var body: some View {
        if let s = weather.snapshot {
            Button { Notch.open(tab: "weather") } label: {
                HStack(spacing: 4) {
                    Text(WeatherFormat.tempUnit(s.now.temperature, fahrenheit: fahrenheit))
                        .font(.system(size: 13, weight: .bold)).monospacedDigit()
                    Image(systemName: WeatherCondition(code: s.now.code).symbol(isDay: s.now.isDay))
                        .font(.system(size: 12)).symbolRenderingMode(.multicolor)
                }
                .padding(.horizontal, 2)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Weather \(s.place), open forecast")
            .help("\(s.place): \(WeatherCondition.text(for: s.now.code))")
        }
    }
}

// MARK: - Profiles bar

/// Bottom sheet listing profiles as chips, like a quick switcher.
private struct DashProfileBar: View {
    @ObservedObject var module: DashboardModule
    let close: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text("Profiles").font(.system(size: 11, weight: .bold)).lineLimit(1).fixedSize()
            Rectangle().fill(Theme.divider).frame(width: 1, height: 24)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(module.profiles) { p in chip(p) }
                    DashNewProfileButton {
                        let id = module.addProfile(name: "Profile \(module.profiles.count + 1)")
                        module.select(id)
                    }
                }
                .padding(.vertical, 1)
            }
            .fixedSize(horizontal: false, vertical: true)
            NotchIconButton(symbol: "xmark", size: 20, help: "Close") { close() }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(white: 0.11)).shadow(color: .black.opacity(0.6), radius: 12, y: -2))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Theme.stroke, lineWidth: 0.5))
        .padding(.horizontal, 24)
    }

    private func chip(_ p: DashProfile) -> some View {
        DashProfileChip(profile: p, on: p.id == module.activeID) { module.select(p.id) }
            .contextMenu {
                Button("Use and pin") { module.select(p.id, pin: true) }
                Button("Duplicate") { _ = module.addProfile(name: p.name + " copy", copying: p) }
                Menu("Rows") {
                    Button("One row") { if let i = module.profiles.firstIndex(where: { $0.id == p.id }) { module.profiles[i].rows = 1 } }
                    Button("Two rows") { if let i = module.profiles.firstIndex(where: { $0.id == p.id }) { module.profiles[i].rows = 2 } }
                }
                Button("Edit in Settings…") { SettingsWindow.show(module: "dashboard") }
                Divider()
                Button("Delete", role: .destructive) {
                    if DashConfirm.ask("Delete profile \u{201C}\(p.name)\u{201D}?", detail: "Its schedules and Focus rules are removed too.", button: "Delete") {
                        module.deleteProfile(p.id)
                    }
                }.disabled(module.profiles.count < 2)
            }
    }
}

private struct DashProfileChip: View {
    let profile: DashProfile
    let on: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: profile.symbol).font(.system(size: 12, weight: .semibold)).foregroundStyle(profile.tint)
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 0) {
                    Text(profile.name).font(.system(size: 11, weight: .bold)).lineLimit(1).truncationMode(.tail)
                        .frame(maxWidth: 96, alignment: .leading)
                    Text(profile.widgetCount == 1 ? "1 widget" : "\(profile.widgetCount) widgets")
                        .font(.system(size: 9, weight: .medium)).foregroundStyle(Theme.secondary).lineLimit(1)
                }
                if on {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 14)).foregroundStyle(.white)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(on ? Theme.cardHover : (hover ? Theme.rowHover : Theme.row)))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).stroke(on ? Color.white.opacity(0.28) : Theme.stroke, lineWidth: on ? 1 : 0.5))
            .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(profile.name)
        .accessibilityLabel("\(profile.name), \(profile.widgetCount) widgets")
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

private struct DashNewProfileButton: View {
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "plus").font(.system(size: 9, weight: .bold))
                Text("New").font(.system(size: 10, weight: .semibold))
            }
            .foregroundStyle(hover ? Color.white : Theme.secondary)
            .padding(.horizontal, 12).frame(height: 32)
            .overlay(Capsule().strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [3, 3])).foregroundStyle(hover ? Theme.secondary : Theme.tertiary))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help("Add a profile")
        .accessibilityLabel("New profile")
    }
}

// MARK: - Slot

private struct DashSlotView: View {
    @ObservedObject var module: DashboardModule
    let resolved: DashboardModule.Resolved
    let hideHeader: Bool
    let editing: Bool
    @State private var hover = false

    var body: some View {
        content
            .clipShape(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
            .background(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous)
                .fill(Color.white.opacity(hover && module.flat && !editing ? 0.03 : 0)))
            .overlay {
                if editing && resolved.slot.kind != .empty {
                    DashEditOverlay(module: module, index: resolved.index, slot: resolved.slot)
                }
            }
            .onHover { hover = $0 }
            .contextMenu { DashSlotMenu(module: module, index: resolved.index, slot: resolved.slot) }
    }

    private var flat: Bool { module.flat }
    /// Widgets whose content reads on its own (events, big temperature, artwork): no title row, like the reference.
    static let untitled: Set<String> = ["calendar", "weather", "media"]
    /// Shorter dashboard names where the feature's own title reads differently from the reference.
    static let titles: [String: String] = ["timer": "Pomodoro"]

    @ViewBuilder private var content: some View {
        switch resolved.slot.kind {
        case .module, .auto:
            if let m = resolved.module {
                DashFrame(title: Self.titles[m.id] ?? m.title, symbol: m.symbol, hideHeader: hideHeader || !module.widgetTitles || Self.untitled.contains(m.id), flat: flat,
                          titleAction: m.hasNotchTab ? { Notch.open(tab: m.id) } : nil) {
                    m.widgetView()
                        .environment(\.dashboardTitlesWidget, !(hideHeader || !module.widgetTitles || Self.untitled.contains(m.id)))
                        .font(.system(size: 12, weight: .semibold))
                }
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { if m.hasNotchTab { Notch.open(tab: m.id) } }
                .help(m.hasNotchTab ? "Double-click to open \(m.title)" : m.title)
            } else {
                DashEmptySlot(module: module, index: resolved.index)
            }
        case .launcher:
            DashFrame(title: "Launcher", symbol: "square.grid.2x2.fill", hideHeader: hideHeader, flat: flat,
                      accessory: AnyView(DashLauncherPager(module: module, index: resolved.index, slot: resolved.slot))) {
                DashLauncherContent(module: module, setID: resolved.slot.ref)
            }
        case .actions:
            DashFrame(title: "Shortcuts", symbol: "bolt.circle.fill", hideHeader: hideHeader, flat: flat) {
                DashActionsContent(module: module)
            }
        case .quote:
            // The quote is its own gradient card in both styles.
            DashQuoteCard(module: module, wide: resolved.slot.wide)
                .padding(.vertical, flat ? 2 : 0).padding(.horizontal, flat ? 8 : 0)
        case .clock:
            DashFrame(title: "Today", symbol: "calendar", hideHeader: true, flat: flat) {
                DashDateCard(wide: resolved.slot.wide)
            }
        case .progress:
            DashFrame(title: "Day Progress", symbol: "sun.horizon.fill", tint: Theme.yellow, hideHeader: hideHeader, flat: flat,
                      accessory: AnyView(Text(DashDayProgress.hoursLabel(module.workStart, module.workEnd))
                        .font(.system(size: 9, weight: .medium)).foregroundStyle(Theme.secondary).monospacedDigit())) {
                DashDayProgress(module: module)
            }
        case .calculator:
            DashFrame(title: "Calculator", symbol: "plus.forwardslash.minus", hideHeader: hideHeader, flat: flat) {
                DashCalculator()
            }
        case .events:
            DashFrame(title: "Today", symbol: "calendar", hideHeader: true, flat: flat) {
                DashEventsCard()
            }
        case .empty:
            DashEmptySlot(module: module, index: resolved.index)
        }
    }
}

/// Dashed outline and a picker button on every slot while editing.
private struct DashEditOverlay: View {
    @ObservedObject var module: DashboardModule
    let index: Int
    let slot: DashSlot

    var body: some View {
        RoundedRectangle(cornerRadius: Theme.radius, style: .continuous)
            .strokeBorder(Theme.blue.opacity(0.7), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            .background(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).fill(Color.black.opacity(0.25)))
            .overlay {
                Menu {
                    DashSlotMenu(module: module, index: index, slot: slot)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: slot.kind == .module ? "square.grid.2x2" : slot.kind.symbol).font(.system(size: 10, weight: .bold))
                        Text("Change").font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(.black)
                    .padding(.horizontal, 10).frame(height: 22)
                    .background(Capsule().fill(Color.white))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Change this widget")
            }
            .contentShape(Rectangle())
    }
}

/// Picker for what a slot shows. Used by the context menu, edit mode and the empty-slot button.
private struct DashSlotMenu: View {
    @ObservedObject var module: DashboardModule
    let index: Int
    let slot: DashSlot

    var body: some View {
        Menu("Show in this slot") {
            Button { module.setSlot(index, DashSlot(kind: .auto)) } label: { Label("Automatic", systemImage: "wand.and.stars") }
            Divider()
            ForEach(module.widgetCandidates, id: \.id) { m in
                Button { module.setSlot(index, DashSlot(kind: .module, ref: m.id, wide: slot.wide)) } label: { Label(m.title, systemImage: m.symbol) }
            }
            Divider()
            ForEach(module.launchers) { l in
                Button { module.setSlot(index, DashSlot(kind: .launcher, ref: l.id, wide: slot.wide)) } label: {
                    Label("Launcher · \(l.name)", systemImage: "square.grid.3x3.fill")
                }
            }
            ForEach([DashSlotKind.clock, .events, .progress, .calculator, .quote, .actions]) { k in
                Button { module.setSlot(index, DashSlot(kind: k, wide: slot.wide)) } label: { Label(k.title, systemImage: k.symbol) }
            }
            Divider()
            Button { module.setSlot(index, DashSlot(kind: .empty)) } label: { Label("Empty", systemImage: "square.dashed") }
        }
        Toggle("Span two slots", isOn: Binding(get: { slot.wide }, set: { v in
            var s = slot; s.wide = v; module.setSlot(index, s)
        }))
        Toggle("Hide widget headers", isOn: Binding(get: { module.active.hideHeaders },
                                                    set: { v in module.updateActive { $0.hideHeaders = v } }))
    }
}

private struct DashEmptySlot: View {
    @ObservedObject var module: DashboardModule
    let index: Int
    @State private var hover = false

    var body: some View {
        Menu {
            DashSlotMenu(module: module, index: index, slot: module.active.slots.indices.contains(index) ? module.active.slots[index] : DashSlot())
        } label: {
            VStack(spacing: 5) {
                Image(systemName: "plus").font(.system(size: 14, weight: .semibold))
                Text("Add widget").font(.system(size: 10, weight: .medium)).lineLimit(1)
            }
            .foregroundStyle(hover ? Theme.secondary : Theme.tertiary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).fill(hover ? Theme.row : .clear))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.radius, style: .continuous)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                    .foregroundStyle(Color.white.opacity(hover ? 0.3 : 0.18))
            )
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .onHover { hover = $0 }
        .accessibilityLabel("Add widget")
    }
}

/// Widget with a small title row: icon + bold name, optional trailing accessory.
private struct DashFrame<Content: View>: View {
    let title: String
    let symbol: String
    var tint: Color = .white
    let hideHeader: Bool
    var flat = false
    var accessory: AnyView? = nil
    var titleAction: (() -> Void)? = nil
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !hideHeader {
                HStack(spacing: 5) {
                    titleLabel.layoutPriority(1)
                    Spacer(minLength: 4)
                    // The accessory (hours, set pager) gives way to the title when the slot is narrow.
                    if let accessory { ViewThatFits(in: .horizontal) { accessory; Color.clear.frame(width: 0, height: 0) } }
                }
                .frame(height: 16)
            }
            content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(.horizontal, 12).padding(.vertical, flat ? 5 : 9)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).fill(flat ? Color.clear : Theme.card))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).stroke(flat ? Color.clear : Theme.stroke, lineWidth: 0.5))
    }

    @ViewBuilder private var titleLabel: some View {
        let label = HStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 11, weight: .semibold)).foregroundStyle(tint)
            Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white).lineLimit(1)
        }
        .accessibilityAddTraits(.isHeader)
        if let titleAction {
            Button(action: titleAction) { label.contentShape(Rectangle()) }.buttonStyle(.plain).help("Open \(title)")
        } else {
            label
        }
    }
}

// MARK: - Launcher

/// "‹ › Set 1 of 2": cycles this slot through the launcher sets.
private struct DashLauncherPager: View {
    @ObservedObject var module: DashboardModule
    let index: Int
    let slot: DashSlot

    var body: some View {
        let sets = module.launchers
        if sets.count > 1 {
            let cur = sets.firstIndex { $0.id == slot.ref } ?? 0
            HStack(spacing: 3) {
                pagerButton("chevron.left", "Previous set") { go(sets, cur - 1) }
                pagerButton("chevron.right", "Next set") { go(sets, cur + 1) }
                Text("Set \(cur + 1) of \(sets.count)").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.secondary)
                    .monospacedDigit().lineLimit(1).fixedSize()
                    .help(sets[cur].name)
            }
        } else if let s = sets.first {
            Text(s.name).font(.system(size: 9, weight: .medium)).foregroundStyle(Theme.tertiary).lineLimit(1)
        }
    }

    private func pagerButton(_ symbol: String, _ help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 8, weight: .bold)).foregroundStyle(Theme.secondary)
                .frame(width: 14, height: 14).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(help).accessibilityLabel(help)
    }

    private func go(_ sets: [LauncherSet], _ i: Int) {
        let n = sets.count
        let next = sets[((i % n) + n) % n]
        var s = slot
        s.kind = .launcher
        s.ref = next.id
        module.setSlot(index, s)
    }
}

private struct DashLauncherContent: View {
    @ObservedObject var module: DashboardModule
    let setID: String
    @State private var page = 0
    @State private var dropping = false
    @State private var showAll = false

    var body: some View {
        Group {
            if let set = module.launcher(setID) {
                if set.items.isEmpty {
                    VStack(spacing: 4) {
                        Image(systemName: "tray.and.arrow.down").font(.system(size: 16)).foregroundStyle(Theme.blue)
                        Text("Drop apps, folders or files").font(.system(size: 10)).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if set.style == .list {
                    list(set)
                } else {
                    grid(set)
                }
            } else {
                Text("This launcher set was deleted. Right-click to pick another.")
                    .font(.system(size: 10)).foregroundStyle(Theme.secondary).lineLimit(3)
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.blue, lineWidth: dropping ? 1.5 : 0))
        .onDrop(of: [UTType.fileURL], isTargeted: $dropping) { providers in
            for p in providers {
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    DispatchQueue.main.async { MainActor.assumeIsolated { module.addToLauncher(setID, paths: [url.path]) } }
                }
            }
            return true
        }
    }

    private func list(_ set: LauncherSet) -> some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 4)], spacing: 3) {
                ForEach(set.items) { item in
                    DashLaunchButton(module: module, setID: setID, item: item, size: 16, layout: .row)
                }
            }
        }
    }

    private func grid(_ set: LauncherSet) -> some View {
        GeometryReader { g in
            let icon: CGFloat = 32
            let perRow = max(1, min(set.perRow, Int((g.size.width + 4) / (icon + 4))))
            let labelled = g.size.height >= 2 * 50
            let rowH: CGFloat = labelled ? 48 : 38
            let usableH = g.size.height - 10
            let rows = max(1, Int((usableH + 2) / rowH))
            let capacity = perRow * rows
            let pages = max(1, Int(ceil(Double(set.items.count) / Double(capacity))))
            let current = min(page, pages - 1)
            // Icons and Pages both page through the set; the dots show where you are.
            let shown = Array(set.items.dropFirst(current * capacity).prefix(capacity))
            VStack(spacing: 2) {
                Spacer(minLength: 0)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: perRow), spacing: 2) {
                    ForEach(shown) { item in
                        DashLaunchButton(module: module, setID: setID, item: item, size: icon, layout: labelled ? .labelled : .icon)
                            .frame(height: rowH)
                    }
                }
                Spacer(minLength: 0)
                HStack(spacing: 4) {
                    if pages > 1 {
                        ForEach(0..<pages, id: \.self) { i in
                            Capsule().fill(i == current ? Color.white : Theme.tertiary)
                                .frame(width: i == current ? 12 : 4, height: 4)
                                .onTapGesture { page = i }
                                .accessibilityLabel("Page \(i + 1) of \(pages)")
                        }
                    }
                }
                .frame(maxWidth: .infinity).frame(height: 8)
                .overlay(alignment: .trailing) {
                    if set.items.count > capacity {
                        Button { showAll = true } label: {
                            Image(systemName: "ellipsis").font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.secondary)
                                .frame(width: 18, height: 10).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).help("Show all \(set.items.count)")
                        .popover(isPresented: $showAll) { DashLauncherPopover(module: module, setID: setID) }
                    }
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 20).onEnded { v in
                if v.translation.width < -20 { page = min(current + 1, pages - 1) }
                if v.translation.width > 20 { page = max(current - 1, 0) }
            })
        }
    }
}

private struct DashLauncherPopover: View {
    @ObservedObject var module: DashboardModule
    let setID: String
    var body: some View {
        ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(64), spacing: 6), count: 5), spacing: 8) {
                ForEach(module.launcher(setID)?.items ?? []) { item in
                    DashLaunchButton(module: module, setID: setID, item: item, size: 36, layout: .labelled)
                }
            }
            .padding(12)
        }
        .frame(width: 370, height: 260)
        .notchStyle()
        .background(Color.black)
    }
}

private struct DashLaunchButton: View {
    enum Layout { case icon, labelled, row }
    @ObservedObject var module: DashboardModule
    let setID: String
    let item: LauncherItem
    let size: CGFloat
    let layout: Layout
    @State private var hover = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button { open() } label: {
            Group {
                switch layout {
                case .row:
                    HStack(spacing: 6) {
                        icon
                        Text(item.displayName).font(.system(size: 11)).lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 5).padding(.vertical, 3)
                case .icon:
                    icon.frame(maxWidth: .infinity)
                case .labelled:
                    VStack(spacing: 2) {
                        icon
                        Text(item.displayName).font(.system(size: 9)).foregroundStyle(Theme.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .background(RoundedRectangle(cornerRadius: 7).fill(hover ? Theme.cardHover : .clear))
            .opacity(item.exists ? 1 : 0.4)
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(item.exists ? item.displayName : "\(item.displayName) (missing)")
        .scaleEffect(hover && layout != .row && !reduceMotion ? 1.06 : 1)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hover)
        .accessibilityLabel(item.displayName)
        .contextMenu {
            Button("Open") { open() }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)]) }
            Divider()
            Button("Set custom icon…") { pickIcon() }
            if item.customIcon != nil {
                Button("Reset icon") { module.updateLauncher(setID) { s in s.items.indices.filter { s.items[$0].id == item.id }.forEach { s.items[$0].customIcon = nil } }; MXIconCache.invalidate() }
            }
            Button("Remove from launcher", role: .destructive) {
                if DashConfirm.ask("Remove \u{201C}\(item.displayName)\u{201D} from this launcher?", detail: "The file itself is not touched.", button: "Remove") {
                    module.updateLauncher(setID) { $0.items.removeAll { $0.id == item.id } }
                }
            }
        }
    }

    private var icon: some View {
        Image(nsImage: MXIconCache.icon(for: item.path, custom: item.customIcon))
            .resizable().interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .frame(width: size, height: size)
    }

    private func open() {
        guard item.exists else { NSSound.beep(); return }
        let url = URL(fileURLWithPath: item.path)
        if item.path.hasSuffix(".app") {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
        } else {
            NSWorkspace.shared.open(url)
        }
        Notch.collapse()
    }

    private func pickIcon() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image, .icns]
        panel.allowsMultipleSelection = false
        panel.level = .popUpMenu
        guard panel.runModal() == .OK, let url = panel.url else { return }
        module.updateLauncher(setID) { s in
            if let i = s.items.firstIndex(where: { $0.id == item.id }) { s.items[i].customIcon = url.path }
        }
        MXIconCache.invalidate()
    }
}

// MARK: - Shortcuts

private struct DashActionsContent: View {
    @ObservedObject var module: DashboardModule
    @ObservedObject private var shortcuts = MXShortcuts.shared
    @State private var page = 0

    var body: some View {
        if !shortcuts.available {
            Text("The Shortcuts app isn't available on this Mac.").font(.system(size: 10)).foregroundStyle(Theme.secondary)
        } else if module.actionNames.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                Text("Pick shortcuts under Settings → Dashboard.").font(.system(size: 10)).foregroundStyle(Theme.secondary)
                Button("Open Shortcuts") { NSWorkspace.shared.open(URL(string: "shortcuts://")!) }
                    .buttonStyle(.plain).font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.blue)
            }
        } else if module.actionsStyle == .list {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 3) { ForEach(module.actionNames, id: \.self) { DashShortcutRow(name: $0) } }
            }
        } else {
            GeometryReader { g in
                let tile: CGFloat = 34
                let perRow = max(1, min(10, Int((g.size.width + 6) / (tile + 10))))
                let labelled = g.size.height >= 56
                let rowH: CGFloat = labelled ? 50 : 40
                let rows = max(1, Int((g.size.height - 8 + 2) / rowH))
                let cap = perRow * rows
                let pages = max(1, Int(ceil(Double(module.actionNames.count) / Double(cap))))
                let cur = min(page, pages - 1)
                let names = Array(module.actionNames.dropFirst(cur * cap).prefix(cap))
                VStack(spacing: 2) {
                    Spacer(minLength: 0)
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: perRow), spacing: 2) {
                        ForEach(names, id: \.self) { DashShortcutTile(name: $0, size: tile, labelled: labelled).frame(height: rowH) }
                    }
                    Spacer(minLength: 0)
                    HStack(spacing: 4) {
                        if pages > 1 {
                            ForEach(0..<pages, id: \.self) { i in
                                Capsule().fill(i == cur ? Color.white : Theme.tertiary).frame(width: i == cur ? 12 : 4, height: 4)
                                    .onTapGesture { page = i }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity).frame(height: 6)
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 20).onEnded { v in
                    if v.translation.width < -20 { page = min(cur + 1, pages - 1) }
                    if v.translation.width > 20 { page = max(cur - 1, 0) }
                })
            }
        }
    }
}

/// Round dark button with a tinted bolt; a dot below while it runs.
private struct DashShortcutTile: View {
    let name: String
    let size: CGFloat
    var labelled = true
    @ObservedObject private var shortcuts = MXShortcuts.shared
    @State private var hover = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let running = shortcuts.running == name
        Button { shortcuts.run(name) } label: {
            VStack(spacing: 3) {
                ZStack {
                    Circle().fill(hover ? Theme.cardHover : Theme.card)
                    Circle().stroke(running ? MXShortcuts.tint(for: name) : Theme.stroke, lineWidth: running ? 1.5 : 0.5)
                    if running { ProgressView().controlSize(.mini) }
                    else { Image(systemName: "bolt.fill").font(.system(size: size * 0.4, weight: .bold)).foregroundStyle(MXShortcuts.tint(for: name)) }
                }
                .frame(width: size, height: size)
                if labelled {
                    Text(name).font(.system(size: 8.5, weight: .medium)).foregroundStyle(Theme.secondary).lineLimit(1).truncationMode(.tail)
                }
            }
            .frame(maxWidth: .infinity)
            .scaleEffect(hover && !reduceMotion ? 1.06 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hover)
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help("Run \u{201C}\(name)\u{201D}")
        .accessibilityLabel("Run shortcut \(name)")
        .contextMenu {
            Button("Run") { shortcuts.run(name) }
            Button("Edit in Shortcuts") { shortcuts.openEditor(name) }
        }
    }
}

private struct DashShortcutRow: View {
    let name: String
    @ObservedObject private var shortcuts = MXShortcuts.shared
    @State private var hover = false
    var body: some View {
        Button { shortcuts.run(name) } label: {
            HStack(spacing: 6) {
                Image(systemName: shortcuts.running == name ? "hourglass" : "bolt.fill")
                    .font(.system(size: 9, weight: .bold)).foregroundStyle(MXShortcuts.tint(for: name)).frame(width: 12)
                Text(name).font(.system(size: 11, weight: .medium)).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6).padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 7).fill(hover ? Theme.rowHover : Theme.row))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help("Run \u{201C}\(name)\u{201D}")
        .accessibilityLabel("Run shortcut \(name)")
    }
}
