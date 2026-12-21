import AppKit
import SwiftUI

/// Menu bar icon: left click opens a compact panel with quick actions from every installed module,
/// right click (or ⌃-click) opens a classic menu.
@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let popover = NSPopover()

    override init() {
        super.init()
        if let b = item.button {
            b.image = NSImage(systemSymbolName: "capsule.portrait.tophalf.filled", accessibilityDescription: "Better Notch")
                ?? NSImage(systemSymbolName: "rectangle.topthird.inset.filled", accessibilityDescription: "Better Notch")
            b.image?.isTemplate = true
            b.action = #selector(toggle(_:))
            b.target = self
            b.sendAction(on: [.leftMouseUp, .rightMouseUp])
            b.toolTip = "Better Notch"
            b.setAccessibilityLabel("Better Notch")
        }
        item.autosaveName = "BetterNotchStatusItem"
        popover.behavior = .transient
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        popover.contentSize = NSSize(width: 320, height: 420)
    }

    @objc private func toggle(_ sender: NSStatusBarButton) {
        let ev = NSApp.currentEvent
        if ev?.type == .rightMouseUp || ev?.modifierFlags.contains(.control) == true {
            if popover.isShown { popover.performClose(nil) }
            item.menu = makeMenu()
            item.button?.performClick(nil)
            return
        }
        if popover.isShown { popover.performClose(nil); return }
        // Fresh content each time: toggle states, installed features and the search reset.
        popover.contentViewController = NSHostingController(rootView: MenuBarPanel(close: { [weak self] in self?.popover.performClose(nil) }))
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        NSApp.activate(ignoringOtherApps: true)
        popover.contentViewController?.view.window?.makeKey()
    }

    private func makeMenu() -> NSMenu {
        let m = NSMenu()
        m.delegate = self
        func add(_ title: String, _ action: Selector, _ key: String = "", symbol: String? = nil) {
            let i = m.addItem(withTitle: title, action: action, keyEquivalent: key)
            i.target = self
            if let symbol { i.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        }
        add("Open Notch", #selector(openNotch), symbol: "capsule.portrait.tophalf.filled")
        m.addItem(.separator())
        add("Features…", #selector(openFeatures), symbol: "square.grid.2x2")
        add("Permissions…", #selector(openPermissions), symbol: "lock.shield")
        add("Settings…", #selector(openSettings), ",", symbol: "gearshape")
        add("Welcome Tour…", #selector(openOnboarding), symbol: "sparkles")
        add("About Better Notch", #selector(openAbout), symbol: "info.circle")
        m.addItem(.separator())
        let quit = m.addItem(withTitle: "Quit Better Notch", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        return m
    }

    // Detach the menu once closed so the next left click shows the panel again.
    nonisolated func menuDidClose(_ menu: NSMenu) {
        DispatchQueue.main.async { MainActor.assumeIsolated { self.item.menu = nil } }
    }

    @objc private func openNotch() { Notch.open(tab: AppSettings.shared.lastTab) }
    @objc private func openSettings() { SettingsWindow.show(page: "general") }
    @objc private func openFeatures() { SettingsWindow.show(page: "features") }
    @objc private func openPermissions() { SettingsWindow.show(page: "permissions") }
    @objc private func openAbout() { SettingsWindow.show(page: "about") }
    @objc private func openOnboarding() { OnboardingWindow.show() }
}

struct MenuBarPanel: View {
    var close: () -> Void = {}
    @ObservedObject var registry = ModuleRegistry.shared
    @State private var query = ""
    @FocusState private var searchFocused: Bool

    private var actions: [QuickAction] {
        let all = registry.allQuickActions
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return all }
        return all.filter { $0.title.localizedCaseInsensitiveContains(q) || $0.keywords.contains { $0.localizedCaseInsensitiveContains(q) } }
    }

    var body: some View {
        let list = actions
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("Better Notch").font(.system(size: 13, weight: .bold))
                Spacer()
                headerButton("capsule.portrait.tophalf.filled", "Open the notch") { close(); Notch.open(tab: AppSettings.shared.lastTab) }
                headerButton("square.grid.2x2", "Features") { close(); SettingsWindow.show(page: "features") }
                headerButton("gearshape", "Settings") { close(); SettingsWindow.show(page: "general") }
                headerButton("power", "Quit Better Notch") { NSApp.terminate(nil) }
            }
            TextField("Search actions", text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($searchFocused)
                .onSubmit { if let first = list.first { first.perform(); close() } }
            if list.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: query.isEmpty ? "square.grid.2x2" : "magnifyingglass").font(.system(size: 20)).foregroundStyle(.secondary)
                    Text(query.isEmpty ? "No quick actions yet" : "No actions match “\(query)”").font(.system(size: 12, weight: .semibold))
                    if query.isEmpty {
                        Text("Install features to get quick actions here.").font(.system(size: 11)).foregroundStyle(.secondary)
                        Button("Open Features") { close(); SettingsWindow.show(page: "features") }.controlSize(.small)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 90), spacing: 8)], spacing: 8) {
                        ForEach(list) { a in QuickActionTile(action: a) }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .padding(14)
        .frame(width: 320, height: 420)
        .onAppear { searchFocused = true }
    }

    private func headerButton(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 20, height: 20).contentShape(Rectangle()) }
            .buttonStyle(.borderless)
            .help(label)
            .accessibilityLabel(label)
    }
}

struct QuickActionTile: View {
    let action: QuickAction
    @State private var tick = false
    @State private var hover = false
    var body: some View {
        let on = action.isOn?() ?? false
        Button {
            action.perform()
            tick.toggle()
        } label: {
            VStack(spacing: 6) {
                Image(systemName: action.symbol).font(.system(size: 15, weight: .semibold))
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(on ? Theme.accent : Color.primary.opacity(hover ? 0.14 : 0.08)))
                    .foregroundStyle(on ? Theme.onAccent : .primary)
                Text(action.title).font(.system(size: 10)).lineLimit(2).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, minHeight: 70)
            .contentShape(Rectangle())
            .id(tick)
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(action.title)
        .accessibilityLabel(action.title)
        .accessibilityValue(action.isOn == nil ? "" : (on ? "On" : "Off"))
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}
