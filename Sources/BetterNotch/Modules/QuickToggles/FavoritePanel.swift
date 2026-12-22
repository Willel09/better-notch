import SwiftUI
import Carbon.HIToolbox

@MainActor
final class FavoritePanel: NSObject, NSWindowDelegate, ObservableObject {
    static let key = prefKey("toggles", "panelShortcut")
    static let shortcut = Shortcut(keyCode: UInt32(kVK_ANSI_V), modifiers: NSEvent.ModifierFlags([.command, .control]).rawValue)
    @AppStorage(prefKey("toggles", "favorites")) private var favorites = "toggles.darkMode,toggles.keepAwake,timer.pomodoro,shelf.open,mixer.micMute,mixer.nextOutput"
    @Published private(set) var conflict = false
    private var hotKey: HotKey?
    private var window: NSPanel?
    private var active = false
    private weak var module: QuickTogglesModule?

    init(module: QuickTogglesModule) { self.module = module }

    var ids: [String] {
        var seen = Set<String>()
        return Array(favorites.split(separator: ",").map(String.init).filter {
            $0 != "toggles.panel" && seen.insert($0).inserted
        }.prefix(12))
    }
    func set(_ id: String, on: Bool) {
        var next = ids.filter { $0 != id }
        if on && next.count < 12 { next.append(id) }
        assert(next.count <= 12 && Set(next).count == next.count)
        favorites = next.joined(separator: ",")
        objectWillChange.send()
    }

    func start() {
        active = true
        bind()
    }

    func bind() {
        hotKey = nil
        conflict = false
        guard active, let s = Shortcut.load(Self.key, default: Self.shortcut) else { return }
        hotKey = HotKey(keyCode: s.keyCode, modifiers: s.flags) { [weak self] in self?.toggle() }
        conflict = hotKey == nil
    }

    func stop() {
        active = false
        hotKey = nil
        conflict = false
        window?.close()
        window = nil
    }

    func windowDidResignKey(_ notification: Notification) { window?.orderOut(nil) }

    func toggle() {
        guard active, let module else { return }
        if let window, window.isVisible { window.orderOut(nil); return }
        module.refresh()
        let w = window ?? NotchPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window = w
        w.delegate = self
        w.isReleasedWhenClosed = false
        w.level = .popUpMenu
        w.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = true
        let host = NSHostingView(rootView: FavoritePanelContent(panel: self, module: module))
        w.contentView = host
        let point = NSEvent.mouseLocation
        let bounds = NSScreen.screens.first { $0.frame.contains(point) }?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
        let size = host.fittingSize
        w.setFrame(NSRect(x: max(bounds.minX, min(bounds.maxX - size.width, point.x - size.width / 2)),
                          y: max(bounds.minY, min(bounds.maxY - size.height, point.y - size.height / 2)),
                          width: size.width, height: size.height), display: true)
        w.makeKeyAndOrderFront(nil)
    }

    func dismiss() { window?.orderOut(nil) }
}

private struct FavoritePanelContent: View {
    @ObservedObject var panel: FavoritePanel
    @ObservedObject var module: QuickTogglesModule
    @ObservedObject var registry = ModuleRegistry.shared

    var body: some View {
        let available = registry.allQuickActions
        let actions = panel.ids.compactMap { id in available.first { $0.id == id } }
        VStack(spacing: 12) {
            HStack {
                Text("Quick Panel").font(.system(size: 14, weight: .bold))
                Spacer()
                NotchIconButton(symbol: "slider.horizontal.3", help: "Choose favorites") {
                    panel.dismiss()
                    SettingsWindow.show(module: "toggles")
                }
                NotchIconButton(symbol: "xmark", help: "Close") { panel.dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            if actions.isEmpty { Text("Choose favorites in Quick Toggles settings.").foregroundStyle(.secondary) }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 3)) {
                ForEach(actions) { action in
                    let on = action.isOn?()
                    Button {
                        panel.dismiss()
                        action.perform()
                    } label: {
                        VStack(spacing: 6) {
                            Image(systemName: action.symbol)
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(on == true ? Color.black : .white)
                                .frame(width: 40, height: 40)
                                .background(Circle().fill(on == true ? Color.white : Color.white.opacity(0.12)))
                            Text(action.title).font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.secondary)
                                .lineLimit(2).multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity, minHeight: 72)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .notchHelp(action.title)
                    .accessibilityValue(on.map { $0 ? "On" : "Off" } ?? "")
                }
            }
        }
        .padding(14).frame(width: 350).fixedSize(horizontal: false, vertical: true)
        .background(.ultraThickMaterial, in: RoundedRectangle(cornerRadius: 20)).notchStyle()
    }
}

struct FavoritePanelSettings: View {
    @ObservedObject var panel: FavoritePanel
    @ObservedObject var registry = ModuleRegistry.shared
    var body: some View {
        Section("Quick Panel") {
            LabeledContent("Open at pointer") {
                ShortcutRecorder(key: FavoritePanel.key, defaultShortcut: FavoritePanel.shortcut) { _ in panel.bind() }
            }
            if panel.conflict { Text("Shortcut unavailable. Choose another combination.").foregroundStyle(.orange) }
            DisclosureGroup("Favorites · \(panel.ids.count)/12") {
                let actions = registry.allQuickActions.filter { $0.id != "toggles.panel" }
                ForEach(actions) { action in
                    let selected = panel.ids.contains(action.id)
                    Toggle(action.title, isOn: Binding(get: { selected }, set: { panel.set(action.id, on: $0) }))
                        .disabled(!selected && panel.ids.count >= 12)
                }
                ForEach(panel.ids.filter { id in !actions.contains { $0.id == id } }, id: \.self) { id in
                    Button("Remove unavailable action: \(id)") { panel.set(id, on: false) }
                }
            }
        }
    }
}
