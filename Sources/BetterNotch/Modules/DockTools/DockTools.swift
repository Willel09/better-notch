import AppKit
@preconcurrency import ApplicationServices
import ScreenCaptureKit
import SwiftUI

private enum DockToolsClick: String, CaseIterable {
    case native = "Keep macOS behavior"
    case minimize = "Minimize focused window"
    case hide = "Hide app"
    case cycle = "Cycle windows"
}

private struct DockToolsTile: Equatable {
    let url: URL?
    let title: String
    let frame: CGRect

    static func at(_ point: CGPoint, dockPID: pid_t) -> Self? {
        guard var element = WSAX.element(at: point) else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, pid == dockPID else { return nil }
        for _ in 0..<5 {
            if WSAX.attr(element, kAXSubroleAttribute) as? String == kAXApplicationDockItemSubrole as String,
               let frame = WSAX.frame(element) {
                let url = WSAX.attr(element, kAXURLAttribute)
                return Self(url: url as? URL ?? (url as? String).flatMap(URL.init(string:)),
                            title: WSAX.attr(element, kAXTitleAttribute) as? String ?? "", frame: frame)
            }
            guard let parent = WSAX.axElement(WSAX.attr(element, kAXParentAttribute)) else { return nil }
            element = parent
        }
        return nil
    }
}

private struct DockToolsWindow: Identifiable {
    let id = UUID()
    let title: String
    let element: AXUIElement?
    let captureID: CGWindowID?
    let minimized: Bool
    var image: NSImage?

    static func list(for app: NSRunningApplication) -> [Self] {
        let pid = app.processIdentifier
        let cgWindows = SwitcherWindow.list(allSpaces: true, apps: [pid: app])
        let ax = WSAX.application(pid)
        var candidates = (WSAX.attr(ax, kAXWindowsAttribute) as? [AXUIElement] ?? []).prefix(40).map {
            (element: $0, title: WSAX.attr($0, kAXTitleAttribute) as? String ?? "",
             frame: WSAX.frame($0), minimized: WSAX.attr($0, kAXMinimizedAttribute) as? Bool ?? false)
        }
        let name = app.localizedName ?? "Window"
        var rows: [Self] = []
        for window in cgWindows.prefix(24) {
            let matches = candidates.indices.filter { index in
                guard let frame = candidates[index].frame, !candidates[index].minimized else { return false }
                return abs(frame.minX - window.frame.minX) + abs(frame.minY - window.frame.minY)
                    + abs(frame.width - window.frame.width) + abs(frame.height - window.frame.height) <= 8
            }
            let named = matches.filter { !window.title.isEmpty && candidates[$0].title == window.title }
            let index = named.count == 1 ? named.first : (matches.count == 1 ? matches.first : nil)
            let match = index.map { candidates.remove(at: $0) }
            // Avoid offering destructive controls for an ambiguous WindowServer-to-AX match.
            guard match != nil || matches.isEmpty else { continue }
            rows.append(Self(title: match.flatMap { $0.title.isEmpty ? nil : $0.title } ?? window.displayTitle,
                             element: match?.element, captureID: window.windowID, minimized: false))
        }
        rows += candidates.map {
            Self(title: $0.title.isEmpty ? name : $0.title, element: $0.element, captureID: nil, minimized: $0.minimized)
        }
        return Array(rows.prefix(24))
    }
}

// AX returns windows in stacking order, which changes every time a window is raised.
// Keep a stable order for repeated Dock clicks; this state stays on DockTools' AX queue.
private final class DockToolsCycleOrder: @unchecked Sendable {
    private var pid: pid_t?
    private var windows: [AXUIElement] = []

    func next(in current: [AXUIElement], after focused: AXUIElement, pid: pid_t) -> AXUIElement? {
        if self.pid != pid {
            self.pid = pid
            windows = []
        }
        windows.removeAll { !current.contains($0) }
        let added = current.filter { !windows.contains($0) }
        windows.append(contentsOf: added)
        guard windows.count > 1, let index = windows.firstIndex(of: focused) else { return nil }
        return windows[(index + 1) % windows.count]
    }
}

@MainActor
final class DockTools: ObservableObject {
    @AppStorage(prefKey("windowsnap", "dock.enabled")) var enabled = false {
        didSet {
            objectWillChange.send()
            if enabled { beginMonitoring() }
            else { stopMonitoring() }
        }
    }
    @AppStorage(prefKey("windowsnap", "dock.click")) fileprivate var click = DockToolsClick.native {
        didSet {
            objectWillChange.send()
            if click == .native { removeClickTap() }
        }
    }
    @Published fileprivate private(set) var rows: [DockToolsWindow] = []
    @Published fileprivate private(set) var loading = false
    @Published fileprivate private(set) var appName = ""

    private static let axQueue = DispatchQueue(label: "docktools.ax", qos: .userInitiated)
    private weak var windowSnap: WindowSnapModule?
    private var timer: Timer?
    private var mouseMonitor: Any?
    private var panel: NSPanel?
    private var targetApp: NSRunningApplication?
    private var tile: DockToolsTile?
    private var hoveredApp: NSRunningApplication?
    private var entered = Date.distantPast
    private var lookupPending = false
    private var manual = false
    private var generation = 0
    private var capture: Task<Void, Never>?
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var swallowingClick = false
    private var cycleOrder = DockToolsCycleOrder()
    private var lastPolledMouse = CGPoint(x: -1, y: -1)

    func start(windowSnap: WindowSnapModule) {
        self.windowSnap = windowSnap
        beginMonitoring()
    }

    private func beginMonitoring() {
        guard enabled, windowSnap != nil, timer == nil else { return }
        let timer = Timer(timeInterval: 0.13, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismiss() }
        }
    }

    func stop() {
        stopMonitoring()
        windowSnap = nil
    }

    private func stopMonitoring() {
        timer?.invalidate()
        timer = nil
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        mouseMonitor = nil
        removeClickTap()
        dismiss()
        cycleOrder = DockToolsCycleOrder()
    }

    func quickActions() -> [QuickAction] {
        guard enabled else { return [] }
        return [
            QuickAction(id: "windowsnap.dock.preview", title: "Preview active app’s windows", symbol: "macwindow.on.rectangle",
                        keywords: ["dock", "windows", "thumbnails"]) { [weak self] in self?.showFrontmost() }
        ]
    }

    private func showFrontmost() {
        guard enabled, timer != nil else { return }
        guard Permissions.isGranted(.accessibility) else { Permissions.request(.accessibility); return }
        guard let app = windowSnap?.externalAppForActions(),
              let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main else { return }
        dismiss()
        show(app, anchor: nil, screen: screen.frame, visible: screen.visibleFrame)
    }

    private func poll() {
        guard enabled, Permissions.isGranted(.accessibility) else {
            if panel != nil || tile != nil { dismiss() }
            return
        }
        if click != .native { installClickTap() }
        guard !manual else { return }
        let mouse = NSEvent.mouseLocation
        // Idle: nothing shown, nothing pending and the pointer has not moved, so there is nothing to look up.
        defer { lastPolledMouse = mouse }
        if panel == nil, tile == nil, mouse == lastPolledMouse, !lookupPending { return }
        if let panel, panel.frame.contains(mouse) { return }
        guard let screen = NSScreen.screens.first(where: { $0.frame.insetBy(dx: -1, dy: -1).contains(mouse) }) else {
            dismiss()
            return
        }
        let frame = screen.frame
        let visible = screen.visibleFrame
        let baseline = NSScreen.screens.first?.frame.maxY ?? 0
        let anchor = tile.map { WSAX.flip($0.frame, baseline: baseline) }
        if let panel, let anchor, anchor.union(panel.frame).insetBy(dx: -4, dy: -4).contains(mouse),
           (panel.frame.minY >= anchor.maxY && mouse.y > anchor.maxY ||
            panel.frame.minX >= anchor.maxX && mouse.x > anchor.maxX ||
            panel.frame.maxX <= anchor.minX && mouse.x < anchor.minX) { return }
        guard mouse.y - frame.minY < 150 || mouse.x - frame.minX < 150 || frame.maxX - mouse.x < 150 else {
            if panel != nil || tile != nil { dismiss() }
            return
        }
        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else {
            dismiss()
            return
        }
        guard !lookupPending else { return }
        lookupPending = true
        let point = CGPoint(x: mouse.x, y: baseline - mouse.y)
        let token = generation
        let dockPID = dock.processIdentifier
        Self.axQueue.async { [weak self] in
            let hit = DockToolsTile.at(point, dockPID: dockPID)
            DispatchQueue.main.async {
                guard let self else { return }
                self.lookupPending = false
                guard self.timer != nil, token == self.generation, self.enabled,
                      hypot(NSEvent.mouseLocation.x - mouse.x, NSEvent.mouseLocation.y - mouse.y) < 14 else { return }
                guard let hit, let app = self.runningApp(for: hit) else {
                    if self.panel != nil || self.tile != nil { self.dismiss() }
                    return
                }
                if self.hoveredApp?.processIdentifier != app.processIdentifier {
                    self.dismiss()
                    self.hoveredApp = app
                    self.entered = Date()
                }
                self.tile = hit
                guard self.panel == nil, Date().timeIntervalSince(self.entered) >= 0.35 else { return }
                self.show(app, anchor: WSAX.flip(hit.frame, baseline: baseline), screen: frame, visible: visible)
            }
        }
    }

    private func runningApp(for hit: DockToolsTile) -> NSRunningApplication? {
        let apps = NSWorkspace.shared.runningApplications.filter {
            !$0.isTerminated && $0.activationPolicy == .regular && $0.processIdentifier != getpid()
        }
        let matches = apps.filter {
            if let url = hit.url, url.isFileURL, let bundle = $0.bundleURL {
                return url.standardizedFileURL.path == bundle.standardizedFileURL.path
            }
            return !hit.title.isEmpty && $0.localizedName == hit.title
        }
        return matches.count == 1 ? matches.first : nil
    }

    private func show(_ app: NSRunningApplication, anchor: CGRect?, screen: CGRect, visible: CGRect) {
        targetApp = app
        manual = anchor == nil
        appName = app.localizedName ?? "Dock app"
        loading = true
        let width = min(390, visible.width)
        let height = min(310, visible.height)
        var x = (anchor?.midX ?? visible.midX) - width / 2
        var y = anchor.map { $0.maxY + 6 } ?? (visible.midY - height / 2)
        if let anchor, anchor.midY - screen.minY > min(anchor.midX - screen.minX, screen.maxX - anchor.midX) {
            x = anchor.midX < screen.midX ? anchor.maxX + 6 : anchor.minX - width - 6
            y = anchor.midY - height / 2
        }
        x = min(max(x, visible.minX), visible.maxX - width)
        y = min(max(y, visible.minY), visible.maxY - height)
        let panel = DockToolsPanel(contentRect: CGRect(x: x, y: y, width: width, height: height),
                                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .popUpMenu
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.onCancel = { [weak self] in self?.dismiss() }
        panel.contentView = DockToolsHost(rootView: DockToolsPreview(tools: self))
        self.panel = panel
        panel.orderFrontRegardless()

        let token = generation
        Self.axQueue.async { [weak self] in
            let rows = DockToolsWindow.list(for: app)
            DispatchQueue.main.async {
                guard let self, self.generation == token else { return }
                self.loading = false
                self.rows = rows
                if Permissions.isGranted(.screenRecording) { self.loadImages() }
            }
        }
    }

    private func loadImages() {
        // Request only the first screenful; keep inaccessible and unrendered windows actionable as text rows.
        let ids = Set(rows.prefix(6).compactMap(\.captureID))
        guard !ids.isEmpty else { return }
        capture = Task {
            guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false) else { return }
            for window in content.windows where ids.contains(window.windowID) {
                guard !Task.isCancelled, window.frame.width > 0, window.frame.height > 0 else { continue }
                let config = SCStreamConfiguration()
                let scale = min(1, 200 / window.frame.width, 120 / window.frame.height)
                config.width = max(1, Int(scale * window.frame.width))
                config.height = max(1, Int(scale * window.frame.height))
                config.ignoreShadowsSingleWindow = true
                config.showsCursor = false
                if let image = try? await SCScreenshotManager.captureImage(
                    contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: config
                ), !Task.isCancelled, let index = rows.firstIndex(where: { $0.captureID == window.windowID }) {
                    rows[index].image = NSImage(cgImage: image, size: .zero)
                }
            }
        }
    }

    fileprivate func dismiss() {
        generation &+= 1
        capture?.cancel()
        capture = nil
        panel?.orderOut(nil)
        panel = nil
        targetApp = nil
        hoveredApp = nil
        tile = nil
        manual = false
        rows = []
        loading = false
    }

    fileprivate func activate(_ row: DockToolsWindow? = nil) {
        guard let app = targetApp else { return }
        dismiss()
        app.activate()
        if let window = row?.element {
            Self.axQueue.async { Self.raise(window) }
        }
    }

    private nonisolated static func raise(_ window: AXUIElement) {
        AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
    }

    fileprivate func close(_ row: DockToolsWindow) {
        guard let window = row.element else { return }
        dismiss()
        Self.axQueue.async {
            guard let button = WSAX.axElement(WSAX.attr(window, kAXCloseButtonAttribute)),
                  AXUIElementPerformAction(button, kAXPressAction as CFString) == .success else {
                DispatchQueue.main.async { NSSound.beep() }
                return
            }
        }
    }

    fileprivate func arrange(_ row: DockToolsWindow, _ operation: WindowSnapModule.Operation) {
        guard let window = row.element else { return }
        activate(row)
        windowSnap?.manageWindow(operation, window: window)
    }

    private func installClickTap() {
        guard tap == nil else { return }
        let mask: CGEventMask = (1 << CGEventType.leftMouseDown.rawValue) | (1 << CGEventType.leftMouseUp.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask,
            callback: { _, type, event, context in
                guard let context else { return Unmanaged.passUnretained(event) }
                let tools = Unmanaged<DockTools>.fromOpaque(context).takeUnretainedValue()
                return MainActor.assumeIsolated {
                    tools.handleClick(type, event: event) ? nil : Unmanaged.passUnretained(event)
                }
            }, userInfo: Unmanaged.passUnretained(self).toOpaque()
        ), let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else { return }
        self.tap = tap
        tapSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    private func removeClickTap() {
        if let tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil
        tapSource = nil
        swallowingClick = false
    }

    private func handleClick(_ type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            swallowingClick = false
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        }
        if type == .leftMouseUp {
            let swallowed = swallowingClick
            swallowingClick = false
            return swallowed
        }
        guard type == .leftMouseDown, enabled, click != .native,
              event.flags.intersection([.maskShift, .maskControl, .maskCommand, .maskAlternate]).isEmpty,
              let tile, tile.frame.contains(event.location), let app = hoveredApp, app.isActive else { return false }
        swallowingClick = true
        let action = click
        let pid = app.processIdentifier
        DispatchQueue.main.async { [weak self] in
            guard let self, self.enabled, self.click == action, self.timer != nil, app.isActive else { return }
            self.dismiss()
            if action == .hide { app.hide(); return }
            let order = self.cycleOrder
            Self.axQueue.async {
                let ax = WSAX.application(pid)
                guard let focused = WSAX.axElement(WSAX.attr(ax, kAXFocusedWindowAttribute)) else { return }
                if action == .minimize {
                    if AXUIElementSetAttributeValue(focused, kAXMinimizedAttribute as CFString, kCFBooleanTrue) != .success {
                        DispatchQueue.main.async { NSSound.beep() }
                    }
                } else if let windows = WSAX.attr(ax, kAXWindowsAttribute) as? [AXUIElement] {
                    let visible = windows.filter { WSAX.attr($0, kAXMinimizedAttribute) as? Bool != true }
                    if let next = order.next(in: visible, after: focused, pid: pid) {
                        Self.raise(next)
                    }
                }
            }
        }
        return true
    }
}

private final class DockToolsPanel: NSPanel {
    var onCancel: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { onCancel?() }
}

private final class DockToolsHost: NSHostingView<DockToolsPreview> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

struct DockToolsSettings: View {
    @ObservedObject var tools: DockTools

    var body: some View {
        Section("Dock") {
            Toggle("Preview windows when hovering over Dock apps", isOn: $tools.enabled)
            if tools.enabled {
                Picker("Click on an active Dock app", selection: $tools.click) {
                    ForEach(DockToolsClick.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                Text("Applies only when you click the Dock icon of the app that is already in front, without modifier keys. Other clicks always behave as in macOS.")
                    .font(.caption).foregroundStyle(.secondary)
                if !Permissions.isGranted(.screenRecording) {
                    Button("Allow Screen Recording for Thumbnails") { Permissions.request(.screenRecording) }
                    Text("Window titles and controls work without thumbnails.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

private struct DockToolsPreview: View {
    @ObservedObject var tools: DockTools
    @State private var expandedRow: DockToolsWindow.ID?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button(tools.appName) { tools.activate() }
                    .buttonStyle(.plain)
                    .font(.system(size: 13, weight: .semibold))
                    .notchHelp("Activate app")
                Spacer()
                Button { tools.dismiss() } label: { Image(systemName: "xmark").frame(width: 36, height: 28) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss preview")
            }
            if tools.loading {
                ProgressView().controlSize(.small)
                Spacer()
            } else if tools.rows.isEmpty {
                Text("No windows available").foregroundStyle(Theme.secondary)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(tools.rows) { row in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 4) {
                                    Button { tools.activate(row) } label: {
                                        HStack {
                                            Group {
                                                if let image = row.image { Image(nsImage: image).resizable().scaledToFit() }
                                                else { Image(systemName: row.minimized ? "minus.rectangle" : "macwindow") }
                                            }
                                            .frame(width: 74, height: 44)
                                            .accessibilityHidden(true)
                                            Text(row.title).lineLimit(2).truncationMode(.middle).notchHelp(row.title)
                                            Spacer(minLength: 0)
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .notchHelp(row.element != nil ? "Show window" : "Activate app")
                                    if row.element != nil {
                                        Button {
                                            expandedRow = expandedRow == row.id ? nil : row.id
                                        } label: {
                                            Image(systemName: "ellipsis.circle")
                                                .frame(width: 40, height: 44)
                                                .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel("Actions for \(row.title)")
                                        .notchHelp("Show actions for \(row.title)")
                                    }
                                }
                                if expandedRow == row.id {
                                    HStack {
                                        action("Maximize", symbol: "arrow.up.left.and.arrow.down.right") {
                                            tools.arrange(row, .layout(.maximize))
                                        }
                                        action("Tile Left", symbol: "rectangle.lefthalf.filled") {
                                            tools.arrange(row, .layout(.leftHalf))
                                        }
                                        action("Tile Right", symbol: "rectangle.righthalf.filled") {
                                            tools.arrange(row, .layout(.rightHalf))
                                        }
                                        action("Move to Next Display", symbol: "display") { tools.arrange(row, .display(1)) }
                                        Spacer()
                                        action("Close Window", symbol: "xmark") { tools.close(row) }
                                    }
                                    .padding(.horizontal, 4)
                                }
                            }
                            .padding(.horizontal, 4)
                            .background(Theme.row, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .font(.system(size: 12))
        .foregroundStyle(.white)
        .background(LinearGradient(colors: [.black, Color.black.opacity(0.88)], startPoint: .top, endPoint: .bottom),
                    in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Color.white.opacity(0.1), lineWidth: 0.5))
        .preferredColorScheme(.dark)
    }

    private func action(_ label: String, symbol: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Image(systemName: symbol)
                .frame(width: 44, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .notchHelp(label)
        .accessibilityLabel(label)
    }
}
