import SwiftUI
import AppKit
import ApplicationServices
import Carbon.HIToolbox

// MARK: - Layouts

enum WindowSnapLayout: String, CaseIterable, Identifiable {
    case leftHalf, rightHalf, leftThird, centerThird, rightThird, leftTwoThirds, rightTwoThirds
    case topLeft, topRight, bottomLeft, bottomRight, maximize, center
    var id: String { rawValue }

    var title: String {
        switch self {
        case .leftHalf: "Left half"
        case .rightHalf: "Right half"
        case .leftThird: "Left third"
        case .centerThird: "Center third"
        case .rightThird: "Right third"
        case .leftTwoThirds: "Left two thirds"
        case .rightTwoThirds: "Right two thirds"
        case .topLeft: "Top left quarter"
        case .topRight: "Top right quarter"
        case .bottomLeft: "Bottom left quarter"
        case .bottomRight: "Bottom right quarter"
        case .maximize: "Maximize"
        case .center: "Center"
        }
    }

    var symbol: String {
        switch self {
        case .leftHalf: "rectangle.lefthalf.filled"
        case .rightHalf: "rectangle.righthalf.filled"
        case .leftThird, .centerThird, .rightThird: "rectangle.split.3x1"
        case .leftTwoThirds, .rightTwoThirds: "rectangle.split.2x1"
        case .topLeft, .topRight, .bottomLeft, .bottomRight: "rectangle.split.2x2"
        case .maximize: "arrow.up.left.and.arrow.down.right"
        case .center: "rectangle.center.inset.filled"
        }
    }

    /// Unit rect with top-left origin (x, y, w, h in 0...1).
    var unit: CGRect {
        let t = 1.0 / 3.0
        switch self {
        case .leftHalf: return CGRect(x: 0, y: 0, width: 0.5, height: 1)
        case .rightHalf: return CGRect(x: 0.5, y: 0, width: 0.5, height: 1)
        case .leftThird: return CGRect(x: 0, y: 0, width: t, height: 1)
        case .centerThird: return CGRect(x: t, y: 0, width: t, height: 1)
        case .rightThird: return CGRect(x: 2 * t, y: 0, width: t, height: 1)
        case .leftTwoThirds: return CGRect(x: 0, y: 0, width: 2 * t, height: 1)
        case .rightTwoThirds: return CGRect(x: t, y: 0, width: 2 * t, height: 1)
        case .topLeft: return CGRect(x: 0, y: 0, width: 0.5, height: 0.5)
        case .topRight: return CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5)
        case .bottomLeft: return CGRect(x: 0, y: 0.5, width: 0.5, height: 0.5)
        case .bottomRight: return CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5)
        case .maximize: return CGRect(x: 0, y: 0, width: 1, height: 1)
        case .center: return CGRect(x: 0.2, y: 0.15, width: 0.6, height: 0.7)
        }
    }

    var defaultShortcut: Shortcut? {
        let m = (NSEvent.ModifierFlags([.control, .option])).rawValue
        func s(_ k: Int) -> Shortcut { Shortcut(keyCode: UInt32(k), modifiers: m) }
        switch self {
        case .leftHalf: return s(kVK_LeftArrow)
        case .rightHalf: return s(kVK_RightArrow)
        case .maximize: return s(kVK_Return)
        case .center: return s(kVK_ANSI_C)
        case .leftThird: return s(kVK_ANSI_D)
        case .centerThird: return s(kVK_ANSI_F)
        case .rightThird: return s(kVK_ANSI_G)
        case .topLeft: return s(kVK_ANSI_U)
        case .topRight: return s(kVK_ANSI_I)
        case .bottomLeft: return s(kVK_ANSI_J)
        case .bottomRight: return s(kVK_ANSI_K)
        case .leftTwoThirds, .rightTwoThirds: return nil
        }
    }

    var shortcutKey: String { prefKey("windowsnap", "shortcut.\(rawValue)") }
    var enabledKey: String { prefKey("windowsnap", "layout.\(rawValue)") }
    var isEnabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
}

private let wsRestoreShortcutKey = prefKey("windowsnap", "shortcut.restore")
private let wsRestoreDefault = Shortcut(keyCode: UInt32(kVK_Delete), modifiers: NSEvent.ModifierFlags([.control, .option]).rawValue)

// MARK: - Accessibility helpers

private enum WSAX {
    static func primaryHeight() -> CGFloat { NSScreen.screens.first?.frame.height ?? 0 }

    static func attr(_ el: AXUIElement, _ name: String) -> AnyObject? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success else { return nil }
        return v as AnyObject?
    }

    static let timeout: Float = 0.25

    static func axElement(_ v: AnyObject?) -> AXUIElement? {
        guard let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    static func axValue(_ v: AnyObject?) -> AXValue? {
        guard let v, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        return (v as! AXValue)
    }

    static func point(_ el: AXUIElement) -> CGPoint? {
        guard let v = axValue(attr(el, kAXPositionAttribute)) else { return nil }
        var p = CGPoint.zero
        return AXValueGetValue(v, .cgPoint, &p) ? p : nil
    }

    static func size(_ el: AXUIElement) -> CGSize? {
        guard let v = axValue(attr(el, kAXSizeAttribute)) else { return nil }
        var s = CGSize.zero
        return AXValueGetValue(v, .cgSize, &s) ? s : nil
    }

    /// Frame in AX (top-left origin) coordinates.
    static func frame(_ el: AXUIElement) -> CGRect? {
        guard let p = point(el), let s = size(el) else { return nil }
        return CGRect(origin: p, size: s)
    }

    static func setFrame(_ el: AXUIElement, _ r: CGRect) {
        var p = r.origin, s = r.size
        if let pv = AXValueCreate(.cgPoint, &p), let sv = AXValueCreate(.cgSize, &s) {
            AXUIElementSetAttributeValue(el, kAXSizeAttribute as CFString, sv)
            AXUIElementSetAttributeValue(el, kAXPositionAttribute as CFString, pv)
            AXUIElementSetAttributeValue(el, kAXSizeAttribute as CFString, sv)
        }
    }

    static func window(from el: AXUIElement) -> AXUIElement? {
        var cur: AXUIElement? = el
        for _ in 0..<12 {
            guard let c = cur else { return nil }
            if let role = attr(c, kAXRoleAttribute) as? String, role == kAXWindowRole as String { return c }
            cur = axElement(attr(c, kAXParentAttribute))
        }
        return nil
    }

    static func windowAt(cocoaPoint p: CGPoint) -> AXUIElement? {
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, timeout)
        var el: AXUIElement?
        guard AXUIElementCopyElementAtPosition(sys, Float(p.x), Float(primaryHeight() - p.y), &el) == .success, let e = el else { return nil }
        var pid: pid_t = 0
        AXUIElementGetPid(e, &pid)
        if pid == getpid() { return nil }
        AXUIElementSetMessagingTimeout(e, timeout)
        return window(from: e)
    }

    static func focusedWindow() -> AXUIElement? {
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid() else { return nil }
        let a = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(a, timeout)
        return axElement(attr(a, kAXFocusedWindowAttribute))
    }

    static func toCocoa(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: primaryHeight() - r.maxY, width: r.width, height: r.height)
    }
    static func toAX(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: primaryHeight() - r.maxY, width: r.width, height: r.height)
    }
}

// MARK: - Overlay model & geometry

@MainActor
private final class WSOverlayModel: ObservableObject {
    @Published var layouts: [WindowSnapLayout] = []
    @Published var hovered: WindowSnapLayout?
}

private enum WSGeometry {
    static let size = CGSize(width: 560, height: 86)
    static let pad: CGFloat = 8
    static let gap: CGFloat = 4
    static let maxTileW: CGFloat = 56

    static var tileSize: (CGFloat) -> CGFloat = { n in
        let avail = size.width - pad * 2 - gap * (n - 1)
        return min(maxTileW, avail / n)
    }

    /// Tile rects relative to the overlay content (top-left origin).
    static func localRects(count: Int) -> [CGRect] {
        guard count > 0 else { return [] }
        let n = CGFloat(count)
        let w = tileSize(n)
        let total = w * n + gap * (n - 1)
        let startX = (size.width - total) / 2
        let h = size.height - pad * 2
        return (0..<count).map { CGRect(x: startX + CGFloat($0) * (w + gap), y: pad, width: w, height: h) }
    }

    static func notchHeight(_ screen: NSScreen) -> CGFloat {
        if screen.safeAreaInsets.top > 0 { return screen.safeAreaInsets.top }
        return max(24, screen.frame.maxY - screen.visibleFrame.maxY)
    }

    /// Rect (Cocoa screen coordinates, bottom-left) of the overlay content.
    static func contentRect(on screen: NSScreen) -> CGRect {
        let top = screen.frame.maxY - notchHeight(screen) - 4
        return CGRect(x: screen.frame.midX - size.width / 2, y: top - size.height, width: size.width, height: size.height)
    }

    static func hit(point p: CGPoint, screen: NSScreen, layouts: [WindowSnapLayout]) -> WindowSnapLayout? {
        let c = contentRect(on: screen)
        // Forgiving vertically: anywhere from the screen top to the bottom of the row.
        guard p.y >= c.minY - 6, p.y <= screen.frame.maxY else { return nil }
        let rects = localRects(count: layouts.count)
        for (i, r) in rects.enumerated() {
            let sx = c.minX + r.minX
            if p.x >= sx - gap / 2 && p.x <= sx + r.width + gap / 2 { return layouts[i] }
        }
        return nil
    }
}

private struct WSTileDiagram: View {
    let layout: WindowSnapLayout
    let active: Bool
    var body: some View {
        GeometryReader { g in
            let u = layout.unit
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(active ? Theme.accent.opacity(0.18) : Color.white.opacity(0.06))
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(active ? Theme.accent : Theme.stroke, lineWidth: active ? 1.2 : 0.8)
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(active ? Theme.accent : Color.white.opacity(0.4))
                    .frame(width: max(2, (g.size.width - 8) * u.width), height: max(2, (g.size.height - 8) * u.height))
                    .offset(x: 4 + (g.size.width - 8) * u.minX, y: 4 + (g.size.height - 8) * u.minY)
            }
        }
        .animation(.easeOut(duration: 0.1), value: active)
    }
}

private struct WSOverlayView: View {
    @ObservedObject var model: WSOverlayModel
    var body: some View {
        let rects = WSGeometry.localRects(count: model.layouts.count)
        ZStack(alignment: .topLeading) {
            ForEach(Array(model.layouts.enumerated()), id: \.element.id) { i, l in
                WSTileDiagram(layout: l, active: model.hovered == l)
                    .frame(width: rects[i].width, height: rects[i].height)
                    .offset(x: rects[i].minX, y: rects[i].minY)
            }
        }
        .frame(width: WSGeometry.size.width, height: WSGeometry.size.height, alignment: .topLeading)
    }
}

// MARK: - Module

@MainActor
final class WindowSnapModule: NotchModule, ObservableObject {
    let id = "windowsnap"
    let title = "Window Snap"
    let symbol = "rectangle.split.2x1.fill"
    let category = ModuleCategory.windows
    let summary = "Drag a window to the top to snap it into halves, thirds or quarters. Shortcuts too."
    let hasNotchTab = false
    var permissions: [PermissionKind] { [.accessibility] }

    private var monitors: [Any] = []
    private var hotKeys: [HotKey] = []
    private let overlayModel = WSOverlayModel()

    // drag tracking
    private var dragWindow: AXUIElement?
    private var startFrame: CGRect?
    private var isWindowDrag = false
    private var overlayShown = false
    private var dragSession = 0
    private var lastPoll = Date.distantPast
    private var polling = false
    private static let axQueue = DispatchQueue(label: "windowsnap.ax", qos: .userInteractive)

    private var previousFrames: [CFHashCode: CGRect] = [:]

    private var gap: CGFloat { CGFloat(UserDefaults.standard.object(forKey: prefKey(id, "gap")) as? Double ?? 6) }
    private var showOverlayOnDrag: Bool { UserDefaults.standard.object(forKey: prefKey(id, "showOverlay")) as? Bool ?? true }

    func start() {
        stop()
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        if let m = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] e in
            let type = e.type
            MainActor.assumeIsolated { self?.handle(type) }
        }) { monitors.append(m) }
        reloadHotkeys()
    }

    func stop() {
        for m in monitors { NSEvent.removeMonitor(m) }
        monitors = []
        hotKeys = []
        endDrag()
    }

    func reloadHotkeys() {
        hotKeys = []
        guard monitors.isEmpty == false else { return }
        for l in WindowSnapLayout.allCases {
            guard let s = Shortcut.load(l.shortcutKey, default: l.defaultShortcut) else { continue }
            if let hk = HotKey(keyCode: s.keyCode, modifiers: s.flags, handler: { [weak self] in self?.applyToFocused(l) }) { hotKeys.append(hk) }
        }
        if let s = Shortcut.load(wsRestoreShortcutKey, default: wsRestoreDefault),
           let hk = HotKey(keyCode: s.keyCode, modifiers: s.flags, handler: { [weak self] in self?.restoreFocused() }) { hotKeys.append(hk) }
    }

    // MARK: drag handling

    private func handle(_ type: NSEvent.EventType) {
        guard AXIsProcessTrusted() else { return }
        switch type {
        case .leftMouseDown:
            endDrag()
            let session = dragSession
            let point = NSEvent.mouseLocation
            Self.axQueue.async { [weak self] in
                let w = WSAX.windowAt(cocoaPoint: point)
                let f = w.flatMap { WSAX.frame($0) }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.dragSession == session, let w, let f else { return }
                        self.dragWindow = w
                        self.startFrame = f
                    }
                }
            }
        case .leftMouseDragged:
            if isWindowDrag { updateOverlay(); return }
            guard let w = dragWindow, let start = startFrame, !polling else { return }
            let now = Date()
            guard now.timeIntervalSince(lastPoll) >= 0.05 else { return }
            lastPoll = now
            polling = true
            let session = dragSession
            Self.axQueue.async { [weak self] in
                let f = WSAX.frame(w)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.dragSession == session else { return }
                        self.polling = false
                        guard let f else { return }
                        let moved = abs(f.minX - start.minX) > 3 || abs(f.minY - start.minY) > 3
                        let resized = abs(f.width - start.width) > 2 || abs(f.height - start.height) > 2
                        if moved && !resized {
                            self.isWindowDrag = true
                            self.updateOverlay()
                        }
                    }
                }
            }
        case .leftMouseUp:
            if isWindowDrag, overlayShown, let w = dragWindow, let layout = overlayModel.hovered,
               NotchOverlay.shared.item?.id == "windowsnap",
               let screen = screenAtCursor() {
                apply(layout, to: w, on: screen)
            }
            endDrag()
        default: break
        }
    }

    private func screenAtCursor() -> NSScreen? {
        let p = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(p) || ($0.frame.minX <= p.x && p.x <= $0.frame.maxX && $0.frame.maxY - 1 <= p.y && p.y <= $0.frame.maxY + 1) }
    }

    private func updateOverlay() {
        guard showOverlayOnDrag, let screen = screenAtCursor() else { dismissOverlay(); return }
        let p = NSEvent.mouseLocation
        let nearTop = p.y >= screen.frame.maxY - 40
        if overlayShown, NotchOverlay.shared.item?.id != "windowsnap" {
            // Another module took over the notch; forget our hover state.
            overlayShown = false
            overlayModel.hovered = nil
            return
        }
        if !overlayShown {
            guard nearTop else { return }
            let layouts = WindowSnapLayout.allCases.filter { $0.isEnabled }
            guard !layouts.isEmpty else { return }
            overlayModel.layouts = layouts
            overlayModel.hovered = nil
            overlayShown = true
            NotchOverlay.shared.present(id: "windowsnap", size: WSGeometry.size, AnyView(WSOverlayView(model: overlayModel)))
        }
        // Dismiss if dragged away from the overlay region.
        let c = WSGeometry.contentRect(on: screen)
        if p.y < c.minY - 30 || p.x < c.minX - 40 || p.x > c.maxX + 40 {
            dismissOverlay()
            return
        }
        let h = WSGeometry.hit(point: p, screen: screen, layouts: overlayModel.layouts)
        if h != overlayModel.hovered { overlayModel.hovered = h }
    }

    private func dismissOverlay() {
        if overlayShown, NotchOverlay.shared.item?.id == "windowsnap" { NotchOverlay.shared.dismiss(id: "windowsnap") }
        overlayShown = false
        overlayModel.hovered = nil
    }

    private func endDrag() {
        dragSession &+= 1
        polling = false
        lastPoll = .distantPast
        dismissOverlay()
        dragWindow = nil
        startFrame = nil
        isWindowDrag = false
    }

    // MARK: applying layouts

    private func targetFrame(_ layout: WindowSnapLayout, on screen: NSScreen, current: CGSize) -> CGRect {
        let g = gap
        let area = screen.visibleFrame.insetBy(dx: g, dy: g)
        if layout == .center {
            let w = min(current.width, area.width), h = min(current.height, area.height)
            return CGRect(x: area.midX - w / 2, y: area.midY - h / 2, width: w, height: h)
        }
        let u = layout.unit
        var r = CGRect(x: area.minX + area.width * u.minX,
                       y: area.minY + area.height * (1 - u.maxY),
                       width: area.width * u.width, height: area.height * u.height)
        let eps = 0.001
        let half = g / 2
        if u.minX > eps { r.origin.x += half; r.size.width -= half }
        if u.maxX < 1 - eps { r.size.width -= half }
        if u.minY > eps { r.size.height -= half }                 // lower tile: top edge is interior
        if u.maxY < 1 - eps { r.origin.y += half; r.size.height -= half } // upper tile: bottom edge interior
        return r
    }

    private func apply(_ layout: WindowSnapLayout, to w: AXUIElement, on screen: NSScreen) {
        guard let cur = WSAX.frame(w) else { return }
        remember(w, cur)
        let t = targetFrame(layout, on: screen, current: cur.size)
        WSAX.setFrame(w, WSAX.toAX(t))
    }

    private func remember(_ w: AXUIElement, _ f: CGRect) {
        if previousFrames.count > 64 { previousFrames.removeAll() }
        previousFrames[CFHash(w)] = f
    }

    func applyToFocused(_ layout: WindowSnapLayout) {
        guard AXIsProcessTrusted() else { Permissions.request(.accessibility); return }
        guard let w = WSAX.focusedWindow(), let f = WSAX.frame(w) else { NSSound.beep(); return }
        let cocoa = WSAX.toCocoa(f)
        let screen = NSScreen.screens.first { $0.frame.contains(CGPoint(x: cocoa.midX, y: cocoa.midY)) }
            ?? NSScreen.screens.max { $0.frame.intersection(cocoa).width * $0.frame.intersection(cocoa).height < $1.frame.intersection(cocoa).width * $1.frame.intersection(cocoa).height }
            ?? NSScreen.main
        guard let screen else { return }
        apply(layout, to: w, on: screen)
    }

    func restoreFocused() {
        guard AXIsProcessTrusted(), let w = WSAX.focusedWindow(), let prev = previousFrames[CFHash(w)] else { NSSound.beep(); return }
        if let cur = WSAX.frame(w) { previousFrames[CFHash(w)] = cur } // toggles between the two
        WSAX.setFrame(w, prev)
    }

    // MARK: UI

    func quickActions() -> [QuickAction] {
        WindowSnapLayout.allCases.filter { $0.isEnabled }.map { l in
            QuickAction(id: "windowsnap.\(l.rawValue)", title: "Snap: \(l.title)", symbol: l.symbol,
                        keywords: ["window", "snap", "tile", "layout"]) { [weak self] in
                // Defer so the command UI can close and the previous app regains focus.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self?.applyToFocused(l) }
            }
        }
    }

    func settingsView() -> AnyView { AnyView(WindowSnapSettings(module: self)) }
}

// MARK: - Settings

private struct WSLayoutRow: View {
    let layout: WindowSnapLayout
    let module: WindowSnapModule
    @State private var enabled: Bool

    init(layout: WindowSnapLayout, module: WindowSnapModule) {
        self.layout = layout
        self.module = module
        _enabled = State(initialValue: layout.isEnabled)
    }

    var body: some View {
        HStack {
            Toggle(isOn: $enabled) {
                Label(layout.title, systemImage: layout.symbol)
            }
            .onChange(of: enabled) { _, v in UserDefaults.standard.set(v, forKey: layout.enabledKey) }
            Spacer()
            ShortcutRecorder(key: layout.shortcutKey, defaultShortcut: layout.defaultShortcut) { _ in module.reloadHotkeys() }
        }
    }
}

private struct WindowSnapSettings: View {
    let module: WindowSnapModule
    @AppStorage(prefKey("windowsnap", "gap")) private var gap: Double = 6
    @AppStorage(prefKey("windowsnap", "showOverlay")) private var showOverlay = true

    var body: some View {
        Form {
            if !Permissions.isGranted(.accessibility) {
                Section { PermissionNeededView(kind: .accessibility).frame(height: 150) }
            }
            Section("Dragging") {
                Toggle("Show layouts when dragging a window to the top", isOn: $showOverlay)
                HStack {
                    Text("Gap")
                    Slider(value: $gap, in: 0...30, step: 1)
                    Text("\(Int(gap)) pt").monospacedDigit().foregroundStyle(.secondary).frame(width: 44, alignment: .trailing)
                }
            }
            Section("Layouts & shortcuts") {
                ForEach(WindowSnapLayout.allCases) { l in WSLayoutRow(layout: l, module: module) }
                HStack {
                    Label("Restore previous size", systemImage: "arrow.uturn.backward")
                    Spacer()
                    ShortcutRecorder(key: wsRestoreShortcutKey, defaultShortcut: wsRestoreDefault) { _ in module.reloadHotkeys() }
                }
            }
        }
        .formStyle(.grouped)
    }
}
