import AppKit
import SwiftUI

/// Menu bar icon: a compact panel with quick actions from every installed module.
@MainActor
final class StatusBarController: NSObject {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let popover = NSPopover()

    override init() {
        super.init()
        if let b = item.button {
            b.image = NSImage(systemSymbolName: "capsule.portrait.tophalf.filled", accessibilityDescription: "Better Notch")
                ?? NSImage(systemSymbolName: "rectangle.topthird.inset.filled", accessibilityDescription: "Better Notch")
            b.action = #selector(toggle(_:))
            b.target = self
            b.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        popover.behavior = .transient
        popover.contentSize = NSSize(width: 320, height: 420)
        popover.contentViewController = NSHostingController(rootView: MenuBarPanel())
    }

    @objc private func toggle(_ sender: NSStatusBarButton) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            let m = NSMenu()
            m.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",").target = self
            m.addItem(withTitle: "Welcome Tour…", action: #selector(openOnboarding), keyEquivalent: "").target = self
            m.addItem(.separator())
            m.addItem(withTitle: "Quit Better Notch", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
            item.menu = m
            item.button?.performClick(nil)
            item.menu = nil
            return
        }
        if popover.isShown { popover.performClose(nil) } else {
            popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    @objc private func openSettings() { SettingsWindow.show(module: nil) }
    @objc private func openOnboarding() { OnboardingWindow.show() }
}

struct MenuBarPanel: View {
    @ObservedObject var registry = ModuleRegistry.shared
    @State private var query = ""

    private var actions: [QuickAction] {
        let all = registry.allQuickActions
        guard !query.isEmpty else { return all }
        let q = query.lowercased()
        return all.filter { $0.title.lowercased().contains(q) || $0.keywords.contains { $0.lowercased().contains(q) } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Better Notch").font(.system(size: 14, weight: .bold))
                Spacer()
                Button { SettingsWindow.show(module: nil) } label: { Image(systemName: "gearshape") }.buttonStyle(.borderless)
                Button { NSApp.terminate(nil) } label: { Image(systemName: "power") }.buttonStyle(.borderless)
            }
            TextField("Search actions", text: $query).textFieldStyle(.roundedBorder)
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 90), spacing: 8)], spacing: 8) {
                    ForEach(actions) { a in QuickActionTile(action: a) }
                }
            }
            if actions.isEmpty {
                Text("Install features in Settings to get quick actions here.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 320, height: 420)
    }
}

struct QuickActionTile: View {
    let action: QuickAction
    @State private var tick = false
    var body: some View {
        let on = action.isOn?() ?? false
        Button {
            action.perform()
            tick.toggle()
        } label: {
            VStack(spacing: 6) {
                Image(systemName: action.symbol).font(.system(size: 16, weight: .semibold))
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(on ? Color.accentColor : Color.primary.opacity(0.08)))
                    .foregroundStyle(on ? .white : .primary)
                Text(action.title).font(.system(size: 10)).lineLimit(2).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, minHeight: 70)
            .id(tick)
        }
        .buttonStyle(.plain)
    }
}
