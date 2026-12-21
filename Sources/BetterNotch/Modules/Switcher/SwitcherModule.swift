import AppKit
import Carbon.HIToolbox
import ScreenCaptureKit
import SwiftUI

@MainActor
final class SwitcherModule: NotchModule, ObservableObject {
    let id = "switcher"
    let title = "App Switcher"
    let symbol = "rectangle.on.rectangle"
    let category = ModuleCategory.windows
    let summary = "Switch windows with live previews and search on ⌥Tab."
    let hasNotchTab = false
    let permissions: [PermissionKind] = [.accessibility, .screenRecording]

    @AppStorage(prefKey("switcher", "modifier")) fileprivate var modifier: SwitcherModifier = .option { didSet { objectWillChange.send() } }
    @AppStorage(prefKey("switcher", "allSpaces")) fileprivate var allSpaces = false { didSet { objectWillChange.send() } }
    @AppStorage(prefKey("switcher", "showMinimized")) fileprivate var showMinimized = false { didSet { objectWillChange.send() } }
    @AppStorage(prefKey("switcher", "simpleMode")) fileprivate var simpleMode = false { didSet { objectWillChange.send() } }
    @AppStorage(prefKey("switcher", "excludedApps")) fileprivate var excludedApps = "" { didSet { objectWillChange.send() } }
    @AppStorage(prefKey("switcher", "displayFilter")) fileprivate var displayFilter: SwitcherDisplayFilter = .all { didSet { objectWillChange.send() } }

    @Published private var windows: [SwitcherWindow] = []
    @Published private(set) var search = ""
    @Published private(set) var selection: SwitcherWindow.ID?
    @Published private(set) var thumbnails: [CGWindowID: NSImage] = [:]

    private var cache: [CGWindowID: (image: NSImage, timestamp: ContinuousClock.Instant)] = [:]
    private var thumbnailTask: Task<Void, Never>?
    private var accessibilityTask: Task<Void, Never>?
    private var activationTask: Task<Void, Never>?
    private var panel: NSPanel?
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var permissionTimer: Timer?
    private var started = false
    private var outsideClickMonitor: Any?
    private var lifecycle = 0
    private var takingInput = false
    private var heldModifier: SwitcherModifier?
    private var swallowedKeys: Set<UInt16> = []

    var results: [SwitcherWindow] {
        guard !search.isEmpty else { return windows }
        return windows.filter {
            $0.appName.localizedStandardContains(search) || $0.title.localizedStandardContains(search)
        }
    }

    func start() {
        guard !started else { return }
        started = true
        installTap()
        // Only poll while the tap is missing (permission not granted yet); no idle polling afterwards.
        guard tap == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.installTap()
                if self.tap != nil { self.permissionTimer?.invalidate(); self.permissionTimer = nil }
            }
        }
        permissionTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func stop() {
        started = false
        lifecycle += 1
        permissionTimer?.invalidate()
        permissionTimer = nil
        if let tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        tapSource = nil
        tap = nil
        swallowedKeys.removeAll()
        takingInput = false
        heldModifier = nil
        activationTask?.cancel()
        activationTask = nil
        finish(activate: false)
        cache.removeAll()
    }

    func quickActions() -> [QuickAction] {
        [QuickAction(id: "switcher.show", title: "Show window switcher", symbol: symbol,
                     keywords: ["window", "app", "switch", "tab"]) { [weak self] in
            guard let self else { return }
            self.installTap()
            guard self.tap != nil else {
                Permissions.request(.accessibility)
                return
            }
            guard !self.takingInput else { return }
            self.takingInput = true
            self.enqueue { $0.show(initialStep: 0) }
        }]
    }

    func settingsView() -> AnyView? {
        AnyView(SwitcherSettings(module: self))
    }

    private func installTap() {
        guard tap == nil, Permissions.isGranted(.accessibility) else { return }
        let types: [CGEventType] = [.keyDown, .keyUp, .flagsChanged]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask, callback: { _, type, event, context in
                guard let context else { return Unmanaged.passUnretained(event) }
                let module = Unmanaged<SwitcherModule>.fromOpaque(context).takeUnretainedValue()
                return MainActor.assumeIsolated {
                    module.handle(type, event: event) ? nil : Unmanaged.passUnretained(event)
                }
            }, userInfo: Unmanaged.passUnretained(self).toOpaque()
        ), let source = CFMachPortCreateRunLoopSource(nil, port, 0) else { return }
        tap = port
        tapSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
    }

    private func enqueue(_ action: @escaping (SwitcherModule) -> Void) {
        let generation = lifecycle
        DispatchQueue.main.async { [weak self] in
            guard let self, self.lifecycle == generation else { return }
            action(self)
        }
    }

    private func handle(_ type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            swallowedKeys.removeAll()
            endKeyboardSession(activate: false)
            return false
        }
        if type == .flagsChanged {
            if let heldModifier, !event.flags.contains(heldModifier.flag) {
                endKeyboardSession(activate: true)
            }
            // The foreground app received the modifier press and needs the matching release.
            return false
        }
        let key = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        if type == .keyUp { return swallowedKeys.remove(key) != nil }
        guard type == .keyDown else { return false }
        if !takingInput && swallowedKeys.contains(key) { return true }

        if key == kVK_Tab {
            let shortcutModifier = modifier
            let relevant = event.flags.intersection([.maskAlternate, .maskControl, .maskCommand])
            let step = event.flags.contains(.maskShift) ? -1 : 1
            if takingInput {
                enqueue { $0.move(by: step) }
            } else if relevant == shortcutModifier.flag {
                takingInput = true
                heldModifier = shortcutModifier
                enqueue { $0.show(initialStep: step) }
            } else {
                return false
            }
        } else {
            guard takingInput else { return false }
            switch Int(key) {
            case kVK_Escape: endKeyboardSession(activate: false)
            case kVK_Return, kVK_ANSI_KeypadEnter: endKeyboardSession(activate: true)
            case kVK_LeftArrow: enqueue { $0.move(by: -1) }
            case kVK_RightArrow: enqueue { $0.move(by: 1) }
            case kVK_Delete: enqueue { $0.editSearch(nil) }
            case kVK_Space: enqueue { $0.editSearch(" ") }
            default:
                guard !event.flags.contains(.maskCommand),
                      let text = NSEvent(cgEvent: event)?.charactersIgnoringModifiers,
                      text.unicodeScalars.contains(where: CharacterSet.letters.contains) else { return false }
                enqueue { $0.editSearch(text) }
            }
        }
        swallowedKeys.insert(key)
        return true
    }

    private func endKeyboardSession(activate: Bool) {
        guard takingInput else { return }
        takingInput = false
        heldModifier = nil
        enqueue { $0.finish(activate: activate) }
    }

    private func move(by step: Int) {
        let matches = results
        guard !matches.isEmpty else { return }
        let index = matches.firstIndex { $0.id == selection } ?? (step < 0 ? 0 : -1)
        selection = matches[(index + step + matches.count) % matches.count].id
    }

    private func editSearch(_ text: String?) {
        if let text {
            guard text != " " || !search.isEmpty else { return }
            search += text
        } else if !search.isEmpty {
            search.removeLast()
        }
        selection = results.first?.id
    }

    private func show(initialStep: Int) {
        activationTask?.cancel()
        let includeAllSpaces = allSpaces
        let includeMinimized = showMinimized
        let excluded = Set(excludedApps.split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        })
        let apps = NSWorkspace.shared.runningApplications.filter {
            !$0.isTerminated && !excluded.contains($0.localizedName?.lowercased() ?? "")
                && !excluded.contains($0.bundleIdentifier?.lowercased() ?? "")
        }
        let appsByPID = Dictionary(apps.map { ($0.processIdentifier, $0) }, uniquingKeysWith: { first, _ in first })
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        let display = displayRect(for: screen)
        let windowList = SwitcherWindow.list(allSpaces: includeAllSpaces, apps: appsByPID)
            .filter { Self.isOn(display: display, frame: $0.frame) }
        windows = windowList
        search = ""
        selection = windows.first?.id
        move(by: initialStep)

        let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 900, height: 600)
        let columns = min(5, max(1, Int((visible.width - 80) / SwitcherGrid.columnPitch)))
        let shownColumns = includeMinimized ? columns : min(columns, max(1, windows.count))
        let rows = min(3, max(1, (windows.count + shownColumns - 1) / shownColumns))
        let availableHeight = max(SwitcherGrid.rowPitch + 76, visible.height - 60)
        let width = max(348, CGFloat(shownColumns) * SwitcherGrid.columnPitch + 26)
        let height = min(availableHeight, CGFloat(rows) * SwitcherGrid.rowPitch + 76)
        let frame = CGRect(x: visible.midX - width / 2, y: visible.midY - height / 2, width: width, height: height)
        showPanel(frame: frame, columns: shownColumns)

        if !simpleMode && Permissions.isGranted(.screenRecording) {
            loadThumbnails(for: windowList, allSpaces: includeAllSpaces, scale: screen?.backingScaleFactor ?? 1)
        }
        let windowPIDs = Set(windowList.map(\.pid))
        let pids = apps.filter {
            (includeMinimized && $0.activationPolicy == .regular) || windowPIDs.contains($0.processIdentifier)
        }.map(\.processIdentifier)
        loadAccessibilityWindows(pids: pids, apps: appsByPID,
                                 includeMinimized: includeMinimized, allSpaces: includeAllSpaces, display: display)
    }

    /// Quartz-space rect (top-left origin) of the display the switcher should limit itself to, or nil for all displays.
    private func displayRect(for pointerScreen: NSScreen?) -> CGRect? {
        guard NSScreen.screens.count > 1, let primary = NSScreen.screens.first else { return nil }
        let target: NSScreen?
        switch displayFilter {
        case .all: return nil
        case .pointer: target = pointerScreen
        case .activeWindow: target = Self.screenOfFrontWindow() ?? pointerScreen
        }
        guard let f = target?.frame else { return nil }
        return CGRect(x: f.minX, y: primary.frame.maxY - f.maxY, width: f.width, height: f.height)
    }

    /// A window belongs to the display that holds its center; windows without a known frame are kept.
    nonisolated fileprivate static func isOn(display: CGRect?, frame: CGRect) -> Bool {
        guard let display, !frame.isNull, !frame.isEmpty else { return true }
        return display.contains(CGPoint(x: frame.midX, y: frame.midY))
    }

    private static func screenOfFrontWindow() -> NSScreen? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let primary = NSScreen.screens.first else { return nil }
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        guard let info = list.first(where: { $0[kCGWindowOwnerPID as String] as? pid_t == pid && $0[kCGWindowLayer as String] as? Int == 0 }),
              let bounds = info[kCGWindowBounds as String] as? NSDictionary,
              let frame = CGRect(dictionaryRepresentation: bounds) else { return nil }
        let center = CGPoint(x: frame.midX, y: primary.frame.maxY - frame.midY)
        return NSScreen.screens.first { $0.frame.contains(center) }
    }

    private func showPanel(frame: CGRect, columns: Int) {
        panel?.orderOut(nil)
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.appearance = NSAppearance(named: .darkAqua)

        let background = NSVisualEffectView(frame: CGRect(origin: .zero, size: frame.size))
        background.material = .underWindowBackground
        background.blendingMode = .behindWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.72).cgColor
        background.layer?.borderWidth = 0.5
        background.layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
        background.layer?.cornerRadius = 22
        background.layer?.masksToBounds = true
        let host = NSHostingView(rootView: SwitcherGrid(module: self, columns: columns))
        host.frame = background.bounds
        host.autoresizingMask = [.width, .height]
        background.addSubview(host)
        panel.contentView = background
        panel.orderFrontRegardless()
        self.panel = panel
        if let m = outsideClickMonitor { NSEvent.removeMonitor(m) }
        // Clicking anywhere outside the switcher (other app) cancels it, also when opened from the command bar.
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.panel != nil else { return }
                self.takingInput = false
                self.heldModifier = nil
                self.finish(activate: false)
            }
        }
    }

    func choose(_ window: SwitcherWindow) {
        selection = window.id
        takingInput = false
        heldModifier = nil
        finish(activate: true)
    }

    private func finish(activate: Bool) {
        let target = activate ? results.first { $0.id == selection } : nil
        if let m = outsideClickMonitor { NSEvent.removeMonitor(m); outsideClickMonitor = nil }
        panel?.orderOut(nil)
        panel = nil
        thumbnailTask?.cancel()
        thumbnailTask = nil
        accessibilityTask?.cancel()
        accessibilityTask = nil
        thumbnails.removeAll()
        windows.removeAll()
        selection = nil
        search = ""
        guard let target else { return }
        let (pid, title, frame, id) = (target.pid, target.title, target.frame, target.id)
        activationTask?.cancel()
        activationTask = Task {
            guard !Task.isCancelled, let app = NSRunningApplication(processIdentifier: pid) else { return }
            let activated = app.activate(options: [])
            let work = Task.detached(priority: .userInitiated) {
                SwitcherAccessibility.activate(pid: pid, title: title, frame: frame, id: id, needsActivation: !activated)
            }
            await withTaskCancellationHandler(operation: { await work.value }, onCancel: { work.cancel() })
        }
    }

    private func loadAccessibilityWindows(pids: [pid_t], apps: [pid_t: NSRunningApplication],
                                          includeMinimized: Bool, allSpaces: Bool, display: CGRect?) {
        accessibilityTask?.cancel()
        let work = Task.detached(priority: .userInitiated) { await SwitcherAccessibility.list(pids: pids) }
        accessibilityTask = Task {
            let snapshots = await withTaskCancellationHandler(operation: { await work.value }, onCancel: { work.cancel() })
            guard !Task.isCancelled else { return }
            var represented: Set<SwitcherAXWindow.ID> = []
            windows = windows.compactMap { window in
                let candidates = (snapshots[window.pid] ?? []).filter {
                    !represented.contains($0.id) && (!window.isOnScreen || !$0.minimized)
                }
                guard let match = SwitcherAccessibility.matches(title: window.title, frame: window.frame, in: candidates).first else { return window }
                represented.insert(match.id)
                if match.minimized && !includeMinimized && allSpaces { return nil }
                var updated = window
                if updated.title.isEmpty { updated.title = match.title }
                updated.minimized = match.minimized
                return updated
            }
            if includeMinimized {
                windows += pids.flatMap { pid -> [SwitcherWindow] in
                    guard let app = apps[pid] else { return [] }
                    return (snapshots[pid] ?? []).compactMap { window in
                        guard window.minimized, !represented.contains(window.id),
                              window.frame.map(SwitcherWindow.hasUsableSize) ?? true,
                              Self.isOn(display: display, frame: window.frame ?? .null) else { return nil }
                        return SwitcherWindow(axWindow: window, app: app)
                    }
                }
            }
            let matches = results
            if !matches.contains(where: { $0.id == selection }) { selection = matches.first?.id }
        }
    }

    private func loadThumbnails(for windows: [SwitcherWindow], allSpaces: Bool, scale: CGFloat) {
        let now = ContinuousClock.now
        cache = cache.filter { now - $0.value.timestamp < .seconds(2) }
        let ids = windows.compactMap(\.windowID)
        for id in ids { thumbnails[id] = cache[id]?.image }
        let missing = ids.filter { cache[$0] == nil }
        guard !missing.isEmpty else { return }

        thumbnailTask = Task {
            guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: !allSpaces),
                  !Task.isCancelled else { return }
            let available = Dictionary(content.windows.map { ($0.windowID, $0) }, uniquingKeysWith: { first, _ in first })
            let targets = missing.compactMap { available[$0] }
            for start in stride(from: 0, to: targets.count, by: 4) {
                guard !Task.isCancelled else { return }
                await withTaskGroup(of: (CGWindowID, CGImage?).self) { group in
                    for target in targets[start..<min(start + 4, targets.count)] {
                        group.addTask { (target.windowID, await Self.capture(target, scale: scale)) }
                    }
                    for await (id, image) in group {
                        guard !Task.isCancelled, let image else { continue }
                        let thumbnail = NSImage(cgImage: image, size: .zero)
                        thumbnails[id] = thumbnail
                        cache[id] = (thumbnail, .now)
                        if cache.count > 64, let oldest = cache.min(by: { $0.value.timestamp < $1.value.timestamp }) {
                            cache.removeValue(forKey: oldest.key)
                        }
                    }
                }
            }
        }
    }

    nonisolated private static func capture(_ window: SCWindow, scale: CGFloat) async -> CGImage? {
        guard !Task.isCancelled, window.frame.width > 0, window.frame.height > 0 else { return nil }
        let factor = min(1, 154 * scale / window.frame.width, 92 * scale / window.frame.height)
        let config = SCStreamConfiguration()
        config.width = max(1, Int((window.frame.width * factor).rounded()))
        config.height = max(1, Int((window.frame.height * factor).rounded()))
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        return try? await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: config
        )
    }
}

fileprivate enum SwitcherDisplayFilter: String, CaseIterable {
    case all = "All displays"
    case pointer = "Display with the pointer"
    case activeWindow = "Display with the active window"
}

fileprivate enum SwitcherModifier: String, CaseIterable {
    case option = "Option"
    case control = "Control"

    var flag: CGEventFlags { self == .option ? .maskAlternate : .maskControl }
    var symbol: String { self == .option ? "⌥" : "⌃" }
}

private struct SwitcherSettings: View {
    @ObservedObject var module: SwitcherModule

    var body: some View {
        Form {
            Section("Keyboard") {
                Picker("Shortcut modifier", selection: $module.modifier) {
                    ForEach(SwitcherModifier.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                LabeledContent("Shortcut", value: "\(module.modifier.symbol)Tab")
                if !Permissions.isGranted(.accessibility) {
                    Button("Grant Accessibility access") { Permissions.request(.accessibility) }
                }
            }
            Section("Windows") {
                Toggle("Show windows from all Spaces", isOn: $module.allSpaces)
                Toggle("Show minimized windows", isOn: $module.showMinimized)
                Picker("Show windows from", selection: $module.displayFilter) {
                    ForEach(SwitcherDisplayFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                Toggle("Simple mode (app icons only)", isOn: $module.simpleMode)
                if !module.simpleMode && !Permissions.isGranted(.screenRecording) {
                    Button("Grant Screen Recording for previews") { Permissions.request(.screenRecording) }
                }
                TextField("Excluded apps", text: $module.excludedApps, prompt: Text("Safari, com.apple.finder"))
                Text("Separate app names or bundle identifiers with commas.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("How it works") {
                Text("Hold \(module.modifier.symbol) and press Tab (with ⇧ to go backwards) to open the switcher. Release \(module.modifier.symbol) to switch, or use ←/→, Return to open, Esc to cancel. Type letters to search by app or window title.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Accessibility is needed to catch the shortcut and raise windows. Screen Recording is only needed for live previews; without it, app icons are shown.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
