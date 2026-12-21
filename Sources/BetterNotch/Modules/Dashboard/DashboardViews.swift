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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let spacing: CGFloat = 8

    var body: some View {
        VStack(spacing: 6) {
            if module.showHeaderBar { DashHeaderBar(module: module, showProfiles: $showProfiles, reduceMotion: reduceMotion) }
            GeometryReader { g in
                let rows = module.resolvedRows()
                let rowH = (g.size.height - spacing * CGFloat(max(0, rows.count - 1))) / CGFloat(max(1, rows.count))
                let unit = (g.size.width - spacing * CGFloat(DashboardModule.slotCount - 1)) / CGFloat(DashboardModule.slotCount)
                VStack(spacing: spacing) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { r, row in
                        if r > 0 && module.flat { Rectangle().fill(Theme.stroke).frame(height: 0.5).padding(.vertical, -spacing / 2) }
                        HStack(spacing: spacing) {
                            ForEach(Array(row.enumerated()), id: \.element.id) { i, res in
                                if i > 0 && module.flat { Rectangle().fill(Theme.stroke).frame(width: 0.5).padding(.horizontal, -spacing / 2) }
                                DashSlotView(module: module, resolved: res, hideHeader: module.active.hideHeaders)
                                    .frame(width: res.slot.wide ? unit * 2 + spacing : unit, height: rowH)
                            }
                        }
                        .frame(width: g.size.width, height: rowH, alignment: .leading)
                    }
                }
            }
            .overlay(alignment: .bottom) {
                if showProfiles {
                    DashProfileBar(module: module) { withAnimation(reduceMotion ? nil : .spring(duration: 0.25)) { showProfiles = false } }
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                        .padding(.bottom, 2)
                }
            }
        }
        .notchStyle()
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: module.activeID)
    }
}

private struct DashHeaderBar: View {
    @ObservedObject var module: DashboardModule
    @Binding var showProfiles: Bool
    var reduceMotion = false
    @ObservedObject private var registry = ModuleRegistry.shared
    @State private var hoverProfile = false

    var body: some View {
        HStack(spacing: 8) {
            Text("Dashboard").font(.system(size: 12, weight: .bold)).foregroundStyle(.white.opacity(0.9)).lineLimit(1).fixedSize()
            Button { withAnimation(reduceMotion ? nil : .spring(duration: 0.25)) { showProfiles.toggle() } } label: {
                HStack(spacing: 5) {
                    Image(systemName: module.active.symbol).font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.accent)
                    Text(module.active.name).font(.system(size: 10, weight: .semibold)).lineLimit(1).truncationMode(.tail)
                        .frame(maxWidth: 110, alignment: .leading)
                    Image(systemName: showProfiles ? "chevron.down" : "chevron.right").font(.system(size: 7, weight: .bold)).foregroundStyle(Theme.tertiary)
                }
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(Capsule().fill(hoverProfile || showProfiles ? Theme.cardHover : Theme.card))
                .overlay(Capsule().stroke(Theme.stroke, lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .onHover { hoverProfile = $0 }
            .accessibilityLabel("Profile \(module.active.name)")
            .help("\(module.activeReason). Click to switch profile.")

            if !module.actionNames.isEmpty {
                Menu {
                    ForEach(module.actionNames, id: \.self) { n in Button(n) { MXShortcuts.shared.run(n) } }
                } label: {
                    Image(systemName: "bolt.fill").font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.secondary)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("Run a shortcut")
                .help("Run a shortcut")
            }
            if module.isManual {
                Image(systemName: "pin.fill").font(.system(size: 8)).foregroundStyle(Theme.tertiary).help(module.activeReason)
            }
            Spacer(minLength: 4)
            if registry.isEnabled("weather"), let w = registry.module("weather") as? WeatherModule {
                DashWeatherGlance(weather: w)
            }
            TimelineView(.everyMinute) { ctx in
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        Text(ctx.date, format: .dateTime.weekday(.abbreviated).day().month(.abbreviated))
                            .foregroundStyle(Theme.secondary)
                        Text(ctx.date, format: .dateTime.hour().minute()).monospacedDigit()
                    }
                    Text(ctx.date, format: .dateTime.hour().minute()).monospacedDigit()
                }
                .font(.system(size: 10, weight: .semibold))
                .lineLimit(1)
            }
        }
        .frame(height: 20)
    }
}

private struct DashWeatherGlance: View {
    @ObservedObject var weather: WeatherModule
    @AppStorage(prefKey("weather", "fahrenheit")) private var fahrenheit = false
    var body: some View {
        if let s = weather.snapshot {
            Button { Notch.open(tab: "weather") } label: {
                HStack(spacing: 4) {
                    Text(WeatherFormat.temp(s.now.temperature, fahrenheit: fahrenheit))
                        .font(.system(size: 11, weight: .semibold, design: .rounded)).monospacedDigit()
                    Image(systemName: WeatherCondition(code: s.now.code).symbol(isDay: s.now.isDay))
                        .font(.system(size: 11)).symbolRenderingMode(.multicolor)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Weather \(s.place), open forecast")
            .help("\(s.place): \(WeatherCondition.text(for: s.now.code))")
        }
    }
}

/// Bottom sheet listing profiles as chips, like a quick switcher.
private struct DashProfileBar: View {
    @ObservedObject var module: DashboardModule
    let close: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text("Profiles").font(.system(size: 11, weight: .bold)).lineLimit(1).fixedSize()
            Rectangle().fill(Theme.stroke).frame(width: 0.5, height: 22)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(module.profiles) { p in chip(p) }
                    DashNewProfileButton {
                        let id = module.addProfile(name: "Profile \(module.profiles.count + 1)")
                        module.select(id)
                    }
                }
            }
            Button { module.clearManual() } label: {
                Image(systemName: "clock.arrow.2.circlepath").font(.system(size: 10, weight: .semibold)).foregroundStyle(module.isManual ? Theme.accent : Theme.tertiary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Automatic profile switching")
            .help(module.isManual ? "Go back to automatic switching" : "Switching automatically (\(module.activeReason))")
            NotchIconButton(symbol: "xmark", size: 20, help: "Close") { close() }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(white: 0.09)).shadow(color: .black.opacity(0.6), radius: 10, y: -2))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Theme.stroke, lineWidth: 0.5))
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
            HStack(spacing: 7) {
                Image(systemName: profile.symbol).font(.system(size: 12, weight: .semibold)).foregroundStyle(on ? Theme.accent : Theme.secondary)
                VStack(alignment: .leading, spacing: 0) {
                    Text(profile.name).font(.system(size: 11, weight: .semibold)).lineLimit(1).truncationMode(.tail)
                        .frame(maxWidth: 104, alignment: .leading)
                    Text(profile.widgetCount == 1 ? "1 widget" : "\(profile.widgetCount) widgets")
                        .font(.system(size: 9)).foregroundStyle(Theme.tertiary).lineLimit(1)
                }
                if on {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 13)).foregroundStyle(.white)
                }
            }
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(Capsule().fill(on || hover ? Theme.cardHover : Theme.card))
            .overlay(Capsule().stroke(on ? Theme.secondary.opacity(0.5) : Theme.stroke, lineWidth: on ? 1 : 0.5))
            .contentShape(Capsule())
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
            .padding(.horizontal, 10).padding(.vertical, 8)
            .overlay(Capsule().strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [3, 3])).foregroundStyle(hover ? Theme.secondary : Theme.tertiary))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help("Add a profile")
    }
}

// MARK: - Slot

private struct DashSlotView: View {
    @ObservedObject var module: DashboardModule
    let resolved: DashboardModule.Resolved
    let hideHeader: Bool
    @State private var hover = false

    var body: some View {
        content
            .clipShape(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
            .background(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous)
                .fill(Color.white.opacity(hover && module.flat ? 0.04 : 0)))
            .onHover { hover = $0 }
            .contextMenu { DashSlotMenu(module: module, index: resolved.index, slot: resolved.slot) }
    }

    @ViewBuilder private var content: some View {
        switch resolved.slot.kind {
        case .module, .auto:
            if let m = resolved.module {
                Group {
                    if module.flat {
                        m.widgetView().padding(.horizontal, 6).padding(.vertical, 4)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    } else {
                        NotchCard(padding: 10) { m.widgetView() }
                    }
                }
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { Notch.open(tab: m.id) }
                    .help("Double-click to open \(m.title)")
            } else {
                DashEmptySlot(module: module, index: resolved.index)
            }
        case .launcher:
            DashFrame(title: module.launcher(resolved.slot.ref)?.name ?? "Launcher", symbol: "square.grid.3x3.fill", hideHeader: hideHeader, flat: module.flat) {
                DashLauncherContent(module: module, setID: resolved.slot.ref)
            }
        case .actions:
            DashFrame(title: "Shortcuts", symbol: "bolt.fill", hideHeader: hideHeader, flat: module.flat) {
                DashActionsContent(module: module)
            }
        case .quote:
            DashFrame(title: "Quote", symbol: "quote.opening", hideHeader: hideHeader, flat: module.flat) {
                DashQuoteContent(module: module, wide: resolved.slot.wide)
            }
        case .clock:
            DashFrame(title: "Today", symbol: "clock.fill", hideHeader: hideHeader, flat: module.flat) {
                DashClockContent(wide: resolved.slot.wide)
            }
        case .empty:
            DashEmptySlot(module: module, index: resolved.index)
        }
    }
}

/// Picker for what a slot shows. Used by the context menu and the empty-slot button.
private struct DashSlotMenu: View {
    @ObservedObject var module: DashboardModule
    let index: Int
    let slot: DashSlot

    var body: some View {
        Menu("Show in this slot") {
            Button { module.setSlot(index, DashSlot(kind: .auto)) } label: { Label("Automatic", systemImage: "wand.and.stars") }
            Divider()
            ForEach(module.widgetCandidates, id: \.id) { m in
                Button { module.setSlot(index, DashSlot(kind: .module, ref: m.id)) } label: { Label(m.title, systemImage: m.symbol) }
            }
            Divider()
            ForEach(module.launchers) { l in
                Button { module.setSlot(index, DashSlot(kind: .launcher, ref: l.id, wide: slot.wide)) } label: {
                    Label("Launcher · \(l.name)", systemImage: "square.grid.3x3.fill")
                }
            }
            Button { module.setSlot(index, DashSlot(kind: .actions, wide: slot.wide)) } label: { Label("Shortcuts", systemImage: "bolt.fill") }
            Button { module.setSlot(index, DashSlot(kind: .clock, wide: slot.wide)) } label: { Label("Clock & progress", systemImage: "clock.fill") }
            Button { module.setSlot(index, DashSlot(kind: .quote, wide: slot.wide)) } label: { Label("Quote", systemImage: "quote.opening") }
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
            .background(
                RoundedRectangle(cornerRadius: Theme.radius, style: .continuous)
                    .fill(hover ? Theme.card : .clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Theme.radius, style: .continuous)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                    .foregroundStyle(Theme.stroke.opacity(hover ? 3 : 2))
            )
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .onHover { hover = $0 }
    }
}

/// Card with an optional small header row.
private struct DashFrame<Content: View>: View {
    let title: String
    let symbol: String
    let hideHeader: Bool
    var flat = false
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !hideHeader {
                HStack(spacing: 5) {
                    Image(systemName: symbol).font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.secondary)
                    Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.secondary).lineLimit(1)
                }
            }
            content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(.horizontal, flat ? 6 : 9).padding(.vertical, flat ? 4 : 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).fill(flat ? Color.clear : Theme.card))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).stroke(flat ? Color.clear : Theme.stroke, lineWidth: 0.5))
    }
}

// MARK: - Launcher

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
                        Image(systemName: "tray.and.arrow.down").font(.system(size: 16)).foregroundStyle(Theme.accent)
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
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.accent, lineWidth: dropping ? 1.5 : 0))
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
            let icon: CGFloat = 30
            let perRow = max(1, min(set.perRow, Int((g.size.width + 6) / (icon + 8))))
            let labelled = g.size.height >= 2 * 46 || (g.size.height >= 46 && g.size.height < 72)
            let rowH: CGFloat = labelled ? 46 : 38
            let paged = set.style == .pages
            let usableH = g.size.height - (paged ? 10 : 0)
            let rows = max(1, Int((usableH + 2) / rowH))
            let capacity = perRow * rows
            let pages = max(1, Int(ceil(Double(set.items.count) / Double(capacity))))
            let current = min(page, pages - 1)
            let overflow = !paged && set.items.count > capacity
            let shown: [LauncherItem] = paged
                ? Array(set.items.dropFirst(current * capacity).prefix(capacity))
                : Array(set.items.prefix(overflow ? capacity - 1 : capacity))
            VStack(spacing: 2) {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: perRow), spacing: 2) {
                    ForEach(shown) { item in
                        DashLaunchButton(module: module, setID: setID, item: item, size: icon, layout: labelled ? .labelled : .icon)
                            .frame(height: rowH)
                    }
                    if overflow {
                        Button { showAll = true } label: {
                            Text("+\(set.items.count - capacity + 1)")
                                .font(.system(size: 11, weight: .semibold))
                                .frame(width: icon, height: icon)
                                .background(RoundedRectangle(cornerRadius: 8).fill(Theme.cardHover))
                                .frame(height: rowH)
                        }
                        .buttonStyle(.plain)
                        .popover(isPresented: $showAll) { DashLauncherPopover(module: module, setID: setID) }
                    }
                }
                Spacer(minLength: 0)
                if paged && pages > 1 {
                    HStack(spacing: 5) {
                        ForEach(0..<pages, id: \.self) { i in
                            Circle().fill(i == current ? Theme.accent : Theme.tertiary).frame(width: 5, height: 5)
                                .onTapGesture { page = i }
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 8)
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 20).onEnded { v in
                guard paged else { return }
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
                    .buttonStyle(.plain).font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.accent)
            }
        } else {
            GeometryReader { g in
                let tile: CGFloat = 26
                let perRow = max(1, min(10, Int((g.size.width + 4) / (tile + 12))))
                let rowH: CGFloat = 42
                let paged = module.actionsStyle == .pages
                let rows = max(1, Int((g.size.height - (paged ? 10 : 0) + 2) / rowH))
                let cap = perRow * rows
                let pages = max(1, Int(ceil(Double(module.actionNames.count) / Double(cap))))
                let cur = min(page, pages - 1)
                let names = Array(module.actionNames.dropFirst(paged ? cur * cap : 0).prefix(cap))
                VStack(spacing: 2) {
                    if module.actionsStyle == .list {
                        ScrollView(showsIndicators: false) {
                            VStack(spacing: 3) { ForEach(module.actionNames, id: \.self) { DashShortcutRow(name: $0) } }
                        }
                    } else {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: perRow), spacing: 2) {
                            ForEach(names, id: \.self) { DashShortcutTile(name: $0, size: tile).frame(height: rowH) }
                        }
                        Spacer(minLength: 0)
                        if paged && pages > 1 {
                            HStack(spacing: 5) {
                                ForEach(0..<pages, id: \.self) { i in
                                    Circle().fill(i == cur ? Theme.accent : Theme.tertiary).frame(width: 5, height: 5).onTapGesture { page = i }
                                }
                            }
                            .frame(maxWidth: .infinity).frame(height: 8)
                        }
                    }
                }
            }
        }
    }
}

private struct DashShortcutTile: View {
    let name: String
    let size: CGFloat
    @ObservedObject private var shortcuts = MXShortcuts.shared
    @State private var hover = false

    var body: some View {
        Button { shortcuts.run(name) } label: {
            VStack(spacing: 3) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(LinearGradient(colors: [MXShortcuts.tint(for: name), MXShortcuts.tint(for: name).opacity(0.65)], startPoint: .top, endPoint: .bottom))
                    if shortcuts.running == name { ProgressView().controlSize(.mini) }
                    else { Image(systemName: "bolt.fill").font(.system(size: size * 0.45, weight: .bold)).foregroundStyle(.white) }
                }
                .frame(width: size, height: size)
                Text(name).font(.system(size: 9)).foregroundStyle(Theme.secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .scaleEffect(hover ? 1.06 : 1)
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
                Text(name).font(.system(size: 11)).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 5).padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 6).fill(hover ? Theme.cardHover : .clear))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help("Run \u{201C}\(name)\u{201D}")
        .accessibilityLabel("Run shortcut \(name)")
    }
}

// MARK: - Quote & clock

private struct DashQuoteContent: View {
    @ObservedObject var module: DashboardModule
    let wide: Bool
    @State private var offset = 0

    var body: some View {
        let q = MXQuotes.quote(offset: offset, includeBuiltIn: module.quotesBuiltIn)
        VStack(alignment: .leading, spacing: 4) {
            Text("\u{201C}\(q.text)\u{201D}")
                .font(.system(size: wide ? 13 : 11, weight: .medium, design: .serif))
                .lineLimit(wide ? 3 : 4)
                .minimumScaleFactor(0.8)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            HStack {
                if !q.author.isEmpty { Text("— \(q.author)").font(.system(size: 9)).foregroundStyle(Theme.tertiary).lineLimit(1) }
                Spacer(minLength: 0)
                Button { withAnimation(.easeInOut(duration: 0.2)) { offset += 1 } } label: {
                    Image(systemName: "arrow.forward.circle.fill").font(.system(size: 12)).foregroundStyle(Theme.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Next quote")
                .help("Next quote")
            }
        }
        .contentShape(Rectangle())
        .contextMenu {
            Button("Copy quote") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(q.author.isEmpty ? q.text : "\(q.text) — \(q.author)", forType: .string)
            }
        }
    }
}

private struct DashClockContent: View {
    let wide: Bool

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { ctx in
            let p = Self.progress(ctx.date)
            if wide {
                HStack(spacing: 14) {
                    clock(ctx.date)
                    VStack(spacing: 6) { bars(p) }
                }
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    clock(ctx.date)
                    Spacer(minLength: 0)
                    bars(p)
                }
            }
        }
    }

    private func clock(_ d: Date) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(d, format: .dateTime.hour().minute())
                .font(.system(size: 24, weight: .semibold, design: .rounded)).monospacedDigit()
            Text(d, format: .dateTime.weekday(.wide).day().month())
                .font(.system(size: 10)).foregroundStyle(Theme.secondary).lineLimit(1)
        }
    }

    @ViewBuilder private func bars(_ p: (Double, Double, Double)) -> some View {
        row("Day", p.0)
        row("Week", p.1)
        row("Year", p.2)
    }

    private func row(_ label: String, _ v: Double) -> some View {
        HStack(spacing: 5) {
            Text(label).font(.system(size: 8, weight: .semibold)).foregroundStyle(Theme.tertiary).frame(width: 26, alignment: .leading)
            NotchBar(value: v, height: 3)
            Text("\(Int(v * 100))%").font(.system(size: 8, weight: .medium)).monospacedDigit().foregroundStyle(Theme.secondary).frame(width: 24, alignment: .trailing)
        }
    }

    static func progress(_ now: Date) -> (Double, Double, Double) {
        let cal = Calendar.current
        func frac(_ c: Calendar.Component) -> Double {
            guard let iv = cal.dateInterval(of: c, for: now) else { return 0 }
            return now.timeIntervalSince(iv.start) / iv.duration
        }
        return (frac(.day), frac(.weekOfYear), frac(.year))
    }
}
