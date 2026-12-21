import AppKit
import SwiftUI
import Carbon.HIToolbox

private let radialSize: CGFloat = 320
private let radialOuter: CGFloat = 150
private let radialInner: CGFloat = 50

@MainActor
final class RadialRingModel: ObservableObject {
    @Published var items: [RadialItem] = []
    @Published var hover: Int?
    @Published var depth = 0
    var icons: [UUID: NSImage] = [:]

    func icon(for item: RadialItem) -> NSImage? {
        if let i = icons[item.id] { return i }
        switch item.kind {
        case .app, .file:
            let img = NSWorkspace.shared.icon(forFile: item.value)
            icons[item.id] = img
            return img
        default: return nil
        }
    }
}

private final class RadialKeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class RadialPanelController {
    let model = RadialRingModel()
    private var panel: NSPanel?
    private var rootItems: [RadialItem] = []
    private var path: [UUID] = []
    private var timer: Timer?
    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var resignObserver: NSObjectProtocol?
    private var holdKeyCode: UInt32?
    private var previousApp: NSRunningApplication?
    private var openedAt = Date()
    private var center = CGPoint.zero

    var isOpen: Bool { panel != nil }

    func show(items: [RadialItem], holdKeyCode: UInt32?) {
        guard !items.isEmpty else { NSSound.beep(); return }
        close(restoreFocus: false)
        previousApp = NSWorkspace.shared.frontmostApplication
        rootItems = items
        path = []
        model.icons = [:]
        model.hover = nil
        refreshItems()
        self.holdKeyCode = holdKeyCode
        openedAt = Date()

        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        var origin = CGPoint(x: mouse.x - radialSize / 2, y: mouse.y - radialSize / 2)
        if let f = screen?.visibleFrame {
            origin.x = min(max(origin.x, f.minX), f.maxX - radialSize)
            origin.y = min(max(origin.y, f.minY), f.maxY - radialSize)
        }
        let frame = NSRect(origin: origin, size: CGSize(width: radialSize, height: radialSize))
        center = CGPoint(x: frame.midX, y: frame.midY)

        let p = RadialKeyPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .popUpMenu
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        p.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: RadialRingView(model: model, back: { [weak self] in self?.back() }))
        host.frame = NSRect(origin: .zero, size: frame.size)
        p.contentView = host
        panel = p
        NSApp.activate(ignoringOtherApps: true)
        p.makeKeyAndOrderFront(nil)

        resignObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: p, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.close(restoreFocus: false) }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown]) { [weak self] e in
            guard let self else { return e }
            nonisolated(unsafe) let event = e
            let consumed = MainActor.assumeIsolated { self.handle(event) == nil }
            return consumed ? nil : e
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.close(restoreFocus: false) }
        }
        let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func close(restoreFocus: Bool) {
        timer?.invalidate(); timer = nil
        if let m = localMonitor { NSEvent.removeMonitor(m) }; localMonitor = nil
        if let m = globalMonitor { NSEvent.removeMonitor(m) }; globalMonitor = nil
        if let o = resignObserver { NotificationCenter.default.removeObserver(o) }; resignObserver = nil
        let p = panel
        panel = nil
        p?.orderOut(nil)
        p?.contentView = nil
        if restoreFocus { previousApp?.activate() }
    }

    private func refreshItems() {
        model.items = Array(radialResolve(rootItems, path: path).prefix(radialMaxItems))
        model.depth = path.count
        model.hover = nil
    }

    private func back() {
        if path.isEmpty { close(restoreFocus: true) } else { path.removeLast(); refreshItems() }
    }

    private func distanceAndIndex() -> (CGFloat, Int?) {
        let m = NSEvent.mouseLocation
        let dx = m.x - center.x
        let dy = center.y - m.y // screen-down
        let dist = hypot(dx, dy)
        let n = model.items.count
        guard n > 0 else { return (dist, nil) }
        let step = 360.0 / Double(n)
        let ang = atan2(Double(dy), Double(dx)) * 180 / .pi
        var a = (ang + 90 + step / 2).truncatingRemainder(dividingBy: 360)
        if a < 0 { a += 360 }
        return (dist, min(n - 1, Int(a / step)))
    }

    private func tick() {
        let (dist, idx) = distanceAndIndex()
        let h: Int? = (dist > radialInner && dist <= radialOuter + 20) ? idx : nil
        if h != model.hover { model.hover = h }
        if let code = holdKeyCode, Date().timeIntervalSince(openedAt) > 0.15 {
            if !CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(code)) {
                holdKeyCode = nil
                if Date().timeIntervalSince(openedAt) > 0.3, let h { select(h) }
            }
        }
    }

    private func handle(_ e: NSEvent) -> NSEvent? {
        switch e.type {
        case .keyDown:
            if e.keyCode == UInt16(kVK_Escape) { close(restoreFocus: true); return nil }
            // Keyboard access: 1…8 pick a slice, Return picks the hovered one, Delete goes back.
            let digits: [UInt16: Int] = [18: 0, 19: 1, 20: 2, 21: 3, 23: 4, 22: 5, 26: 6, 28: 7]
            if let i = digits[e.keyCode], model.items.indices.contains(i) { select(i); return nil }
            if e.keyCode == UInt16(kVK_Return), let h = model.hover { select(h); return nil }
            if e.keyCode == UInt16(kVK_Delete) { back(); return nil }
            return e
        default:
            let (dist, idx) = distanceAndIndex()
            if dist > radialOuter + 10 { close(restoreFocus: false); return nil }
            if dist <= radialInner { back(); return nil }
            if let idx { select(idx) }
            return nil
        }
    }

    private func select(_ i: Int) {
        guard model.items.indices.contains(i) else { return }
        let item = model.items[i]
        if item.kind == .submenu {
            holdKeyCode = nil
            path.append(item.id)
            refreshItems()
            return
        }
        let prev = previousApp
        close(restoreFocus: false)
        RadialRunner.run(item, previousApp: prev)
    }
}

@MainActor
enum RadialRunner {
    static func run(_ item: RadialItem, previousApp: NSRunningApplication?) {
        switch item.kind {
        case .app:
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: item.value), configuration: cfg) { _, error in
                if error != nil { DispatchQueue.main.async { NSSound.beep() } }
            }
        case .file:
            if !NSWorkspace.shared.open(URL(fileURLWithPath: item.value)) { NSSound.beep() }
        case .url:
            var s = item.value.trimmingCharacters(in: .whitespaces)
            if !s.contains("://") { s = "https://" + s }
            if let u = URL(string: s), NSWorkspace.shared.open(u) {} else { NSSound.beep() }
        case .action:
            guard let a = ModuleRegistry.shared.allQuickActions.first(where: { $0.id == item.value }) else { NSSound.beep(); return }
            previousApp?.activate()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { a.perform() }
        case .submenu:
            break
        }
    }
}

// MARK: - View

private struct RadialWedge: Shape {
    var index: Int
    var count: Int
    var inner: CGFloat
    var outer: CGFloat

    func path(in rect: CGRect) -> Path {
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let step = 360.0 / Double(count)
        let mid = -90 + Double(index) * step
        let gap = count > 1 ? 1.5 : 0
        let a0 = Angle.degrees(mid - step / 2 + gap)
        let a1 = Angle.degrees(mid + step / 2 - gap)
        var p = Path()
        if count == 1 {
            p.addEllipse(in: CGRect(x: c.x - outer, y: c.y - outer, width: outer * 2, height: outer * 2))
            p.addEllipse(in: CGRect(x: c.x - inner, y: c.y - inner, width: inner * 2, height: inner * 2))
            return p
        }
        p.addArc(center: c, radius: outer, startAngle: a0, endAngle: a1, clockwise: false)
        p.addArc(center: c, radius: inner, startAngle: a1, endAngle: a0, clockwise: true)
        p.closeSubpath()
        return p
    }
}

struct RadialRingView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var model: RadialRingModel
    var back: () -> Void

    var body: some View {
        let n = max(model.items.count, 1)
        ZStack {
            ForEach(Array(model.items.enumerated()), id: \.element.id) { i, item in
                let hovered = model.hover == i
                RadialWedge(index: i, count: n, inner: radialInner + 4, outer: radialOuter)
                    .fill(hovered ? Theme.blue.opacity(0.9) : Color.black.opacity(0.82), style: FillStyle(eoFill: n == 1))
                    .overlay(RadialWedge(index: i, count: n, inner: radialInner + 4, outer: radialOuter)
                        .stroke(Color.white.opacity(0.14), lineWidth: 0.75))
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: hovered)
                let mid = (-90 + Double(i) * 360.0 / Double(n)) * .pi / 180
                let r = (radialInner + radialOuter) / 2 + 2
                iconView(item, hovered: hovered)
                    .position(x: radialSize / 2 + CGFloat(cos(mid)) * r, y: radialSize / 2 + CGFloat(sin(mid)) * r)
                    .allowsHitTesting(false)
            }
            Circle().fill(Color.black.opacity(0.85))
                .frame(width: radialInner * 2 - 4, height: radialInner * 2 - 4)
                .overlay(Circle().stroke(Color.white.opacity(0.12), lineWidth: 1))
            centerLabel.frame(width: radialInner * 2 - 16)
        }
        .frame(width: radialSize, height: radialSize)
    }

    @ViewBuilder private var centerLabel: some View {
        if let h = model.hover, model.items.indices.contains(h) {
            Text(model.items[h].title).font(.system(size: 11, weight: .semibold)).foregroundStyle(.white)
                .multilineTextAlignment(.center).lineLimit(3).minimumScaleFactor(0.8)
        } else {
            Image(systemName: model.depth > 0 ? "chevron.backward" : "xmark")
                .font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.secondary)
        }
    }

    @ViewBuilder private func iconView(_ item: RadialItem, hovered: Bool) -> some View {
        let fg: Color = hovered ? .black : .white
        Group {
            if let img = model.icon(for: item) {
                Image(nsImage: img).resizable().frame(width: 36, height: 36)
            } else {
                Image(systemName: symbol(for: item)).font(.system(size: 22, weight: .medium)).foregroundStyle(fg)
            }
        }
        .scaleEffect(hovered && !reduceMotion ? 1.15 : 1)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: hovered)
        .accessibilityLabel(item.title)
    }

    private func symbol(for item: RadialItem) -> String {
        switch item.kind {
        case .url: return "link"
        case .submenu: return "ellipsis.circle"
        case .action: return item.symbol.isEmpty ? "bolt.fill" : item.symbol
        default: return "app"
        }
    }
}
