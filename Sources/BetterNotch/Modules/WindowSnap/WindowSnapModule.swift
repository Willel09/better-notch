import SwiftUI
import AppKit
@preconcurrency import ApplicationServices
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

private enum WSDisplayMove: String, CaseIterable, Identifiable {
    case previous, next
    var id: String { rawValue }
    var title: String { self == .next ? "Move window to next display" : "Move window to previous display" }
    var symbol: String { self == .next ? "arrow.right.to.line" : "arrow.left.to.line" }
    var offset: Int { self == .next ? 1 : -1 }
    var shortcutKey: String { prefKey("windowsnap", "shortcut.display.\(rawValue)") }
}

// MARK: - Accessibility helpers

enum WSAX {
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

    @discardableResult
    static func setFrame(_ el: AXUIElement, _ r: CGRect) -> Bool {
        var p = r.origin, s = r.size
        if let pv = AXValueCreate(.cgPoint, &p), let sv = AXValueCreate(.cgSize, &s) {
            let originalSize = size(el)
            if originalSize != s { AXUIElementSetAttributeValue(el, kAXSizeAttribute as CFString, sv) }
            let positioned = AXUIElementSetAttributeValue(el, kAXPositionAttribute as CFString, pv) == .success
            let resized = originalSize == s || AXUIElementSetAttributeValue(el, kAXSizeAttribute as CFString, sv) == .success
            return positioned || resized && originalSize != s
        }
        return false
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

    static func element(at p: CGPoint) -> AXUIElement? {
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, timeout)
        var el: AXUIElement?
        guard AXUIElementCopyElementAtPosition(sys, Float(p.x), Float(p.y), &el) == .success, let e = el else { return nil }
        return e
    }

    static func windowAt(_ p: CGPoint) -> AXUIElement? {
        guard let e = element(at: p) else { return nil }
        var pid: pid_t = 0
        AXUIElementGetPid(e, &pid)
        if pid == getpid() { return nil }
        AXUIElementSetMessagingTimeout(e, timeout)
        return window(from: e)
    }

    static func application(_ pid: pid_t) -> AXUIElement {
        let a = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(a, timeout)
        return a
    }

    static func flip(_ r: CGRect, baseline: CGFloat) -> CGRect {
        CGRect(x: r.minX, y: baseline - r.maxY, width: r.width, height: r.height)
    }
}

// Mutated only on the module's serial AX queue. Keep window identity, not its hash.
private final class WSHistory: @unchecked Sendable {
    private let lifetime = NSLock()
    private var active = true
    var frames: [AXUIElement: CGRect] = [:]

    var isActive: Bool { lifetime.withLock { active } }
    func stop() { lifetime.withLock { active = false } }

    func remember(_ frame: CGRect, for window: AXUIElement) {
        if frames.count >= 64, frames[window] == nil { frames.removeAll() }
        frames[window] = frame
    }
}

// MARK: - Overlay model & geometry

@MainActor
private final class WSOverlayModel: ObservableObject {
    @Published var layouts: [WindowSnapLayout] = []
    @Published var hovered: WindowSnapLayout?
}

private struct WSGroup {
    let title: String
    let cols: Int
    let rows: Int
    let layouts: [WindowSnapLayout]   // row-major
    let width: CGFloat
}

private struct WSCell { let layout: WindowSnapLayout; let rect: CGRect }

private enum WSGeometry {
    static let size = CGSize(width: 600, height: 100)
    static let sidePad: CGFloat = 20
    static let headerH: CGFloat = 22
    static let cellsTop: CGFloat = 28
    static let cellsH: CGFloat = 46
    static let cellGap: CGFloat = 3

    static let groups: [WSGroup] = [
        WSGroup(title: "Quarters", cols: 2, rows: 2, layouts: [.topLeft, .topRight, .bottomLeft, .bottomRight], width: 104),
        WSGroup(title: "Split Screen", cols: 2, rows: 1, layouts: [.leftHalf, .rightHalf], width: 104),
        WSGroup(title: "Maximize", cols: 1, rows: 1, layouts: [.maximize], width: 54),
        WSGroup(title: "Thirds", cols: 3, rows: 1, layouts: [.leftThird, .centerThird, .rightThird], width: 104),
        WSGroup(title: "More", cols: 3, rows: 1, layouts: [.leftTwoThirds, .rightTwoThirds, .center], width: 84),
    ]

    /// Group frames (local, top-left origin), spread across the width.
    static func groupFrames() -> [CGRect] {
        let total = groups.reduce(0) { $0 + $1.width }
        let gap = (size.width - sidePad * 2 - total) / CGFloat(groups.count - 1)
        var x = sidePad
        return groups.map { g in
            defer { x += g.width + gap }
            return CGRect(x: x, y: cellsTop, width: g.width, height: cellsH)
        }
    }

    static func cells(enabled: [WindowSnapLayout]) -> [WSCell] {
        var out: [WSCell] = []
        for (g, f) in zip(groups, groupFrames()) {
            let cw = (f.width - cellGap * CGFloat(g.cols - 1)) / CGFloat(g.cols)
            let ch = (f.height - cellGap * CGFloat(g.rows - 1)) / CGFloat(g.rows)
            for (i, l) in g.layouts.enumerated() where enabled.contains(l) {
                let c = i % g.cols, r = i / g.cols
                out.append(WSCell(layout: l, rect: CGRect(x: f.minX + CGFloat(c) * (cw + cellGap), y: f.minY + CGFloat(r) * (ch + cellGap), width: cw, height: ch)))
            }
        }
        return out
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
        guard p.y >= c.minY - 6, p.y <= screen.frame.maxY else { return nil }
        let lx = p.x - c.minX
        let ly = c.maxY - p.y            // top-left origin inside the overlay
        let slack: CGFloat = cellGap + 1
        for cell in cells(enabled: layouts) where cell.rect.insetBy(dx: -slack, dy: -slack).contains(CGPoint(x: lx, y: ly)) {
            return cell.layout
        }
        return nil
    }
}

private struct WSOverlayView: View {
    @ObservedObject var model: WSOverlayModel
    var body: some View {
        let cells = WSGeometry.cells(enabled: model.layouts)
        let frames = WSGeometry.groupFrames()
        ZStack(alignment: .topLeading) {
            HStack(spacing: 6) {
                Image(systemName: "macwindow.on.rectangle").font(.system(size: 10, weight: .semibold))
                Text("Snap Window").font(.system(size: 11, weight: .bold))
                Spacer()
                Text("Halves, quarters & thirds").font(.system(size: 9)).foregroundStyle(Theme.secondary)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, WSGeometry.sidePad - 4)
            .frame(width: WSGeometry.size.width, height: WSGeometry.headerH, alignment: .leading)
            ForEach(Array(zip(WSGeometry.groups, frames)).filter { pair in pair.0.layouts.contains { model.layouts.contains($0) } }, id: \.0.title) { g, f in
                Text(g.title).font(.system(size: 8, weight: .medium)).foregroundStyle(Theme.tertiary)
                    .frame(width: f.width + 20).offset(x: f.minX - 10, y: f.maxY + 5)
            }
            ForEach(cells, id: \.layout.id) { c in
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(model.hovered == c.layout ? Color.white.opacity(0.95) : Color.white.opacity(0.16))
                    .frame(width: c.rect.width, height: c.rect.height)
                    .offset(x: c.rect.minX, y: c.rect.minY)
                    .animation(.easeOut(duration: 0.1), value: model.hovered)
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
    let summary = "Tile, maximize or move windows between displays. Optional Dock previews and controls."
    let hasNotchTab = false
    var permissions: [PermissionKind] {
        [.accessibility] + (dockTools.enabled ? [.screenRecording] : [])
    }

    private var monitors: [Any] = []
    private var hotKeys: [HotKey] = []
    private let overlayModel = WSOverlayModel()
    fileprivate let dockTools = DockTools()
    fileprivate let greenButton = WindowSnapGreenButton()
    private var workspaceObserver: NSObjectProtocol?
    private var lastExternalApp: NSRunningApplication?
    private var history = WSHistory()

    // drag tracking
    private var dragWindow: AXUIElement?
    private var startFrame: CGRect?
    private var isWindowDrag = false
    private var overlayShown = false
    private var dragSession = 0
    private var lastPoll = Date.distantPast
    private var polling = false
    private static let axQueue = DispatchQueue(label: "windowsnap.ax", qos: .userInteractive)

    private var gap: CGFloat { CGFloat(UserDefaults.standard.object(forKey: prefKey(id, "gap")) as? Double ?? 6) }
    private var showOverlayOnDrag: Bool { UserDefaults.standard.object(forKey: prefKey(id, "showOverlay")) as? Bool ?? true }

    func start() {
        stop()
        rememberFrontmost()
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.rememberFrontmost() }
        }
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        if let m = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] e in
            let type = e.type
            MainActor.assumeIsolated { self?.handle(type) }
        }) { monitors.append(m) }
        reloadHotkeys()
        greenButton.start(module: self)
        dockTools.start(windowSnap: self)
    }

    func stop() {
        for m in monitors { NSEvent.removeMonitor(m) }
        monitors = []
        hotKeys = []
        endDrag()
        greenButton.stop()
        dockTools.stop()
        if let workspaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver) }
        workspaceObserver = nil
        lastExternalApp = nil
        history.stop()
        history = WSHistory()
    }

    private func rememberFrontmost() {
        if let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid() {
            lastExternalApp = app
        }
    }

    func externalAppForActions() -> NSRunningApplication? {
        rememberFrontmost()
        guard let app = lastExternalApp, !app.isTerminated else { return nil }
        return app
    }

    func reloadHotkeys() {
        hotKeys = []
        guard workspaceObserver != nil else { return }
        for l in WindowSnapLayout.allCases where l.isEnabled {
            guard let s = Shortcut.load(l.shortcutKey, default: l.defaultShortcut) else { continue }
            if let hk = HotKey(keyCode: s.keyCode, modifiers: s.flags, handler: { [weak self] in self?.applyToFocused(l) }) { hotKeys.append(hk) }
        }
        if let s = Shortcut.load(wsRestoreShortcutKey, default: wsRestoreDefault),
           let hk = HotKey(keyCode: s.keyCode, modifiers: s.flags, handler: { [weak self] in self?.restoreFocused() }) { hotKeys.append(hk) }
        for move in WSDisplayMove.allCases {
            if let s = Shortcut.load(move.shortcutKey, default: nil),
               let hk = HotKey(keyCode: s.keyCode, modifiers: s.flags, handler: { [weak self] in
                   self?.moveFocused(move)
               }) { hotKeys.append(hk) }
        }
    }

    // MARK: drag handling

    private func handle(_ type: NSEvent.EventType) {
        guard AXIsProcessTrusted() else { return }
        switch type {
        case .leftMouseDown:
            endDrag()
            let session = dragSession
            let mouse = NSEvent.mouseLocation
            let point = CGPoint(x: mouse.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - mouse.y)
            Self.axQueue.async { [weak self] in
                let w = WSAX.windowAt(point)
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
                manageWindow(.layout(layout), window: w, on: screen)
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

    private nonisolated static func targetFrame(
        _ layout: WindowSnapLayout, in visible: CGRect, current: CGSize, gap: CGFloat
    ) -> CGRect {
        if layout == .maximize { return visible }
        let g = min(max(0, gap), min(visible.width, visible.height) / 8)
        let area = visible.insetBy(dx: g, dy: g)
        if layout == .center {
            let w = min(current.width, area.width), h = min(current.height, area.height)
            return CGRect(x: area.midX - w / 2, y: area.midY - h / 2, width: w, height: h)
        }
        let u = layout.unit
        var r = CGRect(x: area.minX + area.width * u.minX,
                       y: area.minY + area.height * u.minY,
                       width: area.width * u.width, height: area.height * u.height)
        let eps = 0.001
        let half = g / 2
        if u.minX > eps { r.origin.x += half; r.size.width -= half }
        if u.maxX < 1 - eps { r.size.width -= half }
        if u.minY > eps { r.origin.y += half; r.size.height -= half }
        if u.maxY < 1 - eps { r.size.height -= half }
        return r
    }

    enum Operation {
        case layout(WindowSnapLayout), display(Int), restore, toggleMaximize
    }

    private struct Display {
        let frame: CGRect
        let visible: CGRect
    }

    func manageWindow(_ operation: Operation, window: AXUIElement? = nil, on screen: NSScreen? = nil) {
        guard workspaceObserver != nil else { return }
        guard AXIsProcessTrusted() else { Permissions.request(.accessibility); return }
        rememberFrontmost()
        let pid = lastExternalApp.flatMap { $0.isTerminated ? nil : $0.processIdentifier }
        guard let baseline = NSScreen.screens.first?.frame.maxY else { return }
        let displays = NSScreen.screens.map {
            Display(frame: WSAX.flip($0.frame, baseline: baseline), visible: WSAX.flip($0.visibleFrame, baseline: baseline))
        }.sorted { ($0.frame.midX, $0.frame.midY) < ($1.frame.midX, $1.frame.midY) }
        let forcedDisplay = screen.map { WSAX.flip($0.frame, baseline: baseline) }
        let gap = gap
        let history = history
        Self.axQueue.async {
            guard history.isActive else { return }
            let element = window ?? pid.flatMap { WSAX.axElement(WSAX.attr(WSAX.application($0), kAXFocusedWindowAttribute)) }
            guard let element, let current = WSAX.frame(element),
                  WSAX.attr(element, "AXFullScreen") as? Bool != true,
                  let sourceIndex = Self.sourceIndex(of: current, among: displays) else {
                DispatchQueue.main.async { NSSound.beep() }
                return
            }
            let source = displays[sourceIndex].visible
            let target: CGRect
            switch operation {
            case .layout(let layout):
                let area = displays.first { $0.frame == forcedDisplay }?.visible ?? source
                target = Self.targetFrame(layout, in: area, current: current.size, gap: gap)
            case .display(let offset):
                guard displays.count > 1 else { DispatchQueue.main.async { NSSound.beep() }; return }
                let destination = displays[(sourceIndex + offset + displays.count) % displays.count].visible
                target = Self.fillsDisplay(current, source) ? destination : Self.moveFrame(current, from: source, to: destination)
            case .restore:
                guard let restored = history.frames[element] else { DispatchQueue.main.async { NSSound.beep() }; return }
                target = restored
            case .toggleMaximize:
                target = Self.fillsDisplay(current, source) ? history.frames[element] ?? source : source
            }
            if history.isActive, target != current {
                if WSAX.setFrame(element, target) { history.remember(current, for: element) }
                else { DispatchQueue.main.async { NSSound.beep() } }
            }
        }
    }

    private nonisolated static func overlap(_ display: CGRect, _ window: CGRect) -> CGFloat {
        let rect = display.intersection(window)
        return rect.isNull ? 0 : rect.width * rect.height
    }

    private nonisolated static func fillsDisplay(_ window: CGRect, _ visible: CGRect) -> Bool {
        abs(visible.minX - window.minX) + abs(visible.minY - window.minY)
            + abs(visible.width - window.width) + abs(visible.height - window.height) < 6
    }

    private nonisolated static func sourceIndex(of window: CGRect, among displays: [Display]) -> Int? {
        displays.indices.max {
            let first = displays[$0].frame
            let second = displays[$1].frame
            let firstArea = overlap(first, window)
            let secondArea = overlap(second, window)
            if firstArea != secondArea { return firstArea < secondArea }
            return hypot(first.midX - window.midX, first.midY - window.midY) >
                hypot(second.midX - window.midX, second.midY - window.midY)
        }
    }

    private nonisolated static func moveFrame(_ frame: CGRect, from source: CGRect, to destination: CGRect) -> CGRect {
        let width = min(frame.width, destination.width)
        let height = min(frame.height, destination.height)
        let xRatio = (frame.midX - source.minX) / source.width
        let yRatio = (frame.midY - source.minY) / source.height
        let x = min(max(destination.minX, destination.minX + xRatio * destination.width - width / 2), destination.maxX - width)
        let y = min(max(destination.minY, destination.minY + yRatio * destination.height - height / 2), destination.maxY - height)
        return CGRect(x: x, y: y, width: width, height: height)
    }

    func applyToFocused(_ layout: WindowSnapLayout) {
        manageWindow(.layout(layout))
    }

    func restoreFocused() {
        manageWindow(.restore)
    }

    private func moveFocused(_ move: WSDisplayMove) { manageWindow(.display(move.offset)) }

    // MARK: UI

    func quickActions() -> [QuickAction] {
        let layouts = WindowSnapLayout.allCases.filter { $0.isEnabled }.map { l in
            QuickAction(id: "windowsnap.\(l.rawValue)", title: l == .maximize ? "Maximize window" : "Snap: \(l.title)", symbol: l.symbol,
                        keywords: ["window", "snap", "tile", "layout"]) { [weak self] in
                self?.applyToFocused(l)
            }
        }
        let displays = WSDisplayMove.allCases.map { move in
            QuickAction(id: "windowsnap.display.\(move.rawValue)", title: move.title, symbol: move.symbol,
                        keywords: ["screen", "monitor"]) { [weak self] in self?.moveFocused(move) }
        }
        let restore = QuickAction(id: "windowsnap.restore", title: "Restore previous window frame", symbol: "arrow.uturn.backward") {
            [weak self] in self?.restoreFocused()
        }
        return layouts + displays + [restore] + dockTools.quickActions()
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
            .onChange(of: enabled) { _, v in
                UserDefaults.standard.set(v, forKey: layout.enabledKey)
                module.reloadHotkeys()
            }
            Spacer()
            ShortcutRecorder(key: layout.shortcutKey, defaultShortcut: layout.defaultShortcut) { _ in module.reloadHotkeys() }
        }
    }
}

private struct WindowSnapSettings: View {
    let module: WindowSnapModule
    @StateObject private var trust = InputTrustWatcher()
    @AppStorage(prefKey("windowsnap", "gap")) private var gap: Double = 6
    @AppStorage(prefKey("windowsnap", "showOverlay")) private var showOverlay = true

    var body: some View {
        Form {
            if !trust.trusted {
                Section { PermissionNeededView(kind: .accessibility).frame(height: 150) }
            }
            Section("Dragging") {
                Toggle("Show layouts when dragging a window to the top", isOn: $showOverlay)
                HStack {
                    Text("Gap")
                    Slider(value: $gap, in: 0...30, step: 1)
                    Text("\(Int(gap)) pt").monospacedDigit().foregroundStyle(.secondary).frame(width: 44, alignment: .trailing)
                }
                Text("Drag a window to the top edge of a display and release over a layout. The gap is the space between tiled windows and the screen edge. Windows in full screen, or ones that refuse to be moved, are left alone (you hear a beep).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Layouts & shortcuts") {
                ForEach(WindowSnapLayout.allCases) { l in WSLayoutRow(layout: l, module: module) }
                HStack {
                    Label("Restore previous window frame", systemImage: "arrow.uturn.backward")
                    Spacer()
                    ShortcutRecorder(key: wsRestoreShortcutKey, defaultShortcut: wsRestoreDefault) { _ in module.reloadHotkeys() }
                }
                Text("Shortcuts apply to the focused window of the frontmost app. Turn a layout off to remove it from the drag overlay and the command bar.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Displays") {
                ForEach(WSDisplayMove.allCases) { move in
                    HStack {
                        Label(move.title, systemImage: move.symbol)
                        Spacer()
                        ShortcutRecorder(key: move.shortcutKey, defaultShortcut: nil) { _ in module.reloadHotkeys() }
                    }
                }
            }
            Section("Maximize") { WSGreenButtonSettings(control: module.greenButton) }
            DockToolsSettings(tools: module.dockTools)
        }
        .formStyle(.grouped)
    }
}

private struct WSGreenButtonSettings: View {
    @ObservedObject var control: WindowSnapGreenButton

    var body: some View {
        Toggle("Maximize using the green window button", isOn: $control.enabled)
        Text("A normal click fills the usable display without entering full screen. Hover and modifier clicks keep macOS behavior. Click again to return to the previous size.")
            .font(.caption).foregroundStyle(.secondary)
    }
}
