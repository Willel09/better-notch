import AppKit
import Carbon.HIToolbox
import Darwin
import SwiftUI

private struct DisplaysScreen: Identifiable {
    let id: CGDirectDisplayID
    let name: String
    let nameKey: String
    let frame: NSRect
    let builtIn: Bool

    init?(_ screen: NSScreen) {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
        id = number.uint32Value
        name = screen.localizedName
        if let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() {
            nameKey = CFUUIDCreateString(nil, uuid) as String
        } else {
            nameKey = String(id)
        }
        frame = screen.frame
        builtIn = CGDisplayIsBuiltin(id) != 0
    }
}

private final class DisplaysBrightnessServices {
    typealias Get = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    typealias Set = @convention(c) (CGDirectDisplayID, Float) -> Int32

    static let queue = DispatchQueue(label: "BetterNotch.Displays.Brightness", qos: .userInitiated)
    static let shared = DisplaysBrightnessServices()

    private let handle: UnsafeMutableRawPointer
    private let getBrightness: Get
    private let setBrightness: Set

    private init?() {
        let path = "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices"
        guard let handle = dlopen(path, RTLD_LAZY | RTLD_LOCAL) else { return nil }
        guard let get = dlsym(handle, "DisplayServicesGetBrightness"),
              let set = dlsym(handle, "DisplayServicesSetBrightness") else {
            dlclose(handle)
            return nil
        }
        self.handle = handle
        getBrightness = unsafeBitCast(get, to: Get.self)
        setBrightness = unsafeBitCast(set, to: Set.self)
    }

    deinit { dlclose(handle) }

    func get(_ id: CGDirectDisplayID) -> Double? {
        var value: Float = 0
        guard getBrightness(id, &value) == 0, value.isFinite else { return nil }
        return min(max(Double(value), 0), 1)
    }

    func set(_ id: CGDirectDisplayID, to value: Double) {
        _ = setBrightness(id, Float(value))
    }
}

@MainActor
final class DisplaysModule: NotchModule, ObservableObject {
    let id = "displays"
    let title = "Displays"
    let symbol = "sun.max.fill"
    let category = ModuleCategory.system
    let summary = "Brightness for every display, software dimming below the minimum, and a brightness HUD."
    let hasNotchTab = true
    let preferredHeight: CGFloat = 200

    @AppStorage(prefKey("displays", "showHUD")) fileprivate var showHUD = true {
        didSet {
            objectWillChange.send()
            if !showHUD { LiveActivityCenter.shared.remove(id) }
        }
    }
    @AppStorage(prefKey("displays", "maxDim")) fileprivate var maxDim = 0.85 {
        didSet {
            for screen in screens where dimLevel(for: screen.id) > dimLimit {
                dim(screen, to: dimLimit)
            }
            objectWillChange.send()
        }
    }
    @AppStorage(prefKey("displays", "displayNames")) private var namesData = Data()
    @AppStorage(prefKey("displays", "brightnessStep")) fileprivate var brightnessStep = 0.0625
    @AppStorage(prefKey("displays", "dimPastMinimum")) fileprivate var dimPastMinimum = true
    @AppStorage(prefKey("displays", "restoreDimming")) fileprivate var restoreDimming = false {
        didSet { if !restoreDimming { savedDimming = Data() } else { persistDimming() } }
    }
    @AppStorage(prefKey("displays", "savedDimming")) private var savedDimming = Data()
    @Published fileprivate private(set) var shortcutUnavailable: Set<String> = []
    private var hotKeys: [String: HotKey] = [:]
    fileprivate static let upKey = prefKey("displays", "shortcut.brightnessUp")
    fileprivate static let downKey = prefKey("displays", "shortcut.brightnessDown")

    @Published fileprivate private(set) var screens: [DisplaysScreen] = []
    @Published fileprivate private(set) var brightness: Double?
    @Published private var dimLevels: [CGDirectDisplayID: Double] = [:]
    private var overlays: [CGDirectDisplayID: NSWindow] = [:]
    private var timer: Timer?
    private var observer: NSObjectProtocol?
    private var pollID: UUID?
    private var revision = 0
    private var lastHUDLevel: Double?
    private var tick = 0

    fileprivate var dimLimit: Double { min(max(maxDim, 0), 0.85) }
    fileprivate var builtIn: DisplaysScreen? { screens.first(where: \.builtIn) }

    private var customNames: [String: String] {
        (try? JSONDecoder().decode([String: String].self, from: namesData)) ?? [:]
    }

    func start() {
        guard timer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.timer != nil else { return }
                self.updateScreens()
            }
        }
        let timer = Timer(timeInterval: 0.3, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                // Fast polling only feeds the HUD; without it a relaxed rate keeps the views current.
                self.tick &+= 1
                if self.showHUD || self.tick % 4 == 0 { self.pollBrightness() }
            }
        }
        timer.tolerance = 0.1
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        updateScreens()
        registerShortcut(Self.upKey, direction: 1)
        registerShortcut(Self.downKey, direction: -1)
        restoreSavedDimming()
    }

    func stop() {
        hotKeys.removeAll()
        shortcutUnavailable = []
        timer?.invalidate()
        timer = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        revision += 1
        pollID = nil
        lastHUDLevel = nil
        brightness = nil
        resetDimming()
        screens = []
        LiveActivityCenter.shared.remove(id)
    }

    fileprivate func registerShortcut(_ key: String, direction: Double, shortcut: Shortcut?? = nil) {
        hotKeys[key] = nil
        shortcutUnavailable.remove(key)
        guard timer != nil, let shortcut = (shortcut ?? Shortcut.load(key, default: nil)) else { return }
        let hotKey = HotKey(keyCode: shortcut.keyCode, modifiers: shortcut.flags) { [weak self] in
            self?.stepBrightness(direction)
        }
        hotKeys[key] = hotKey
        if hotKey == nil { shortcutUnavailable.insert(key) }
    }

    /// Steps the display under the pointer: hardware brightness on the built-in panel
    /// (continuing into software dimming at the minimum), software brightness elsewhere.
    private func stepBrightness(_ direction: Double) {
        let location = NSEvent.mouseLocation
        let target = NSScreen.screens.first { NSMouseInRect(location, $0.frame, false) }.flatMap(DisplaysScreen.init)
            ?? builtIn ?? screens.first
        guard let screen = target else { return }
        let step = min(max(brightnessStep, 0.01), 0.25)
        if screen.builtIn {
            let dimmed = dimLevel(for: screen.id)
            if direction > 0, dimmed > 0 {
                dim(screen, to: dimmed - step)
            } else if let current = brightness {
                if direction < 0, current <= 0.001, dimPastMinimum {
                    dim(screen, to: dimmed + step)
                } else {
                    setBrightness(current + direction * step, for: screen)
                }
            }
        } else {
            dim(screen, to: dimLevel(for: screen.id) - direction * step)
        }
    }

    private func persistDimming() {
        guard restoreDimming else { return }
        let map = Dictionary(uniqueKeysWithValues: screens.map { ($0.nameKey, dimLevel(for: $0.id)) }.filter { $0.1 > 0 })
        savedDimming = (try? JSONEncoder().encode(map)) ?? Data()
    }

    private func restoreSavedDimming() {
        guard restoreDimming, let map = try? JSONDecoder().decode([String: Double].self, from: savedDimming) else { return }
        for screen in screens { if let level = map[screen.nameKey], level > 0 { dim(screen, to: level) } }
    }

    fileprivate func dimLevel(for id: CGDirectDisplayID) -> Double { dimLevels[id, default: 0] }

    fileprivate func displayName(_ screen: DisplaysScreen) -> String {
        let name = customNames[screen.nameKey]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? screen.name : name
    }

    fileprivate func nameBinding(for screen: DisplaysScreen) -> Binding<String> {
        Binding(get: { self.customNames[screen.nameKey] ?? "" }, set: { name in
            var names = self.customNames
            names[screen.nameKey] = name.isEmpty ? nil : name
            guard let data = try? JSONEncoder().encode(names) else { return }
            self.namesData = data
            self.objectWillChange.send()
        })
    }

    fileprivate func setBrightness(_ value: Double, for screen: DisplaysScreen) {
        guard timer != nil, builtIn?.id == screen.id, brightness != nil else { return }
        let value = min(max(value, 0), 1)
        brightness = value
        revision += 1
        DisplaysBrightnessServices.queue.async {
            DisplaysBrightnessServices.shared?.set(screen.id, to: value)
        }
    }

    fileprivate func dim(_ screen: DisplaysScreen, to requestedLevel: Double) {
        guard timer != nil, let screen = screens.first(where: { $0.id == screen.id }) else { return }
        let level = min(max(requestedLevel, 0), dimLimit)
        if level == 0 {
            removeOverlay(screen.id)
            persistDimming()
            return
        }
        let overlay = overlays[screen.id] ?? makeOverlay(frame: screen.frame)
        overlays[screen.id] = overlay
        overlay.setFrame(screen.frame, display: false)
        overlay.alphaValue = level
        if !overlay.isVisible { overlay.orderFrontRegardless() }
        dimLevels[screen.id] = level
        persistDimming()
    }

    private func updateScreens() {
        let previousBuiltIn = builtIn?.id
        screens = NSScreen.screens.compactMap(DisplaysScreen.init)
        let connected = Set(screens.map(\.id))
        for id in Array(overlays.keys) where !connected.contains(id) {
            removeOverlay(id)
        }
        for screen in screens {
            overlays[screen.id]?.setFrame(screen.frame, display: false)
        }
        if previousBuiltIn != builtIn?.id {
            revision += 1
            brightness = nil
            lastHUDLevel = nil
            LiveActivityCenter.shared.remove(id)
        }
        pollBrightness()
    }

    private func makeOverlay(frame: NSRect) -> NSWindow {
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.backgroundColor = .black
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.isExcludedFromWindowsMenu = true
        window.hidesOnDeactivate = false
        window.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()) - 1)
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        return window
    }

    private func removeOverlay(_ id: CGDirectDisplayID) {
        overlays.removeValue(forKey: id)?.orderOut(nil)
        dimLevels[id] = nil
    }

    private func resetDimming() {
        for window in overlays.values { window.orderOut(nil) }
        overlays.removeAll()
        dimLevels.removeAll()
    }

    private func pollBrightness() {
        guard timer != nil, pollID == nil, let displayID = builtIn?.id else { return }
        let pollID = UUID()
        self.pollID = pollID
        let revision = self.revision
        DisplaysBrightnessServices.queue.async { [weak self] in
            let value = DisplaysBrightnessServices.shared?.get(displayID)
            Task { @MainActor [weak self] in
                guard let self, self.pollID == pollID else { return }
                self.pollID = nil
                guard self.revision == revision else { return }
                self.updateBrightness(value)
            }
        }
    }

    private func updateBrightness(_ value: Double?) {
        if brightness != value { brightness = value }
        guard let value else {
            lastHUDLevel = nil
            return
        }
        if let previous = lastHUDLevel, abs(previous - value) < 0.01 - Double(Float.ulpOfOne) { return }
        defer { lastHUDLevel = value }
        guard lastHUDLevel != nil, showHUD else { return }
        LiveActivityCenter.shared.flash(LiveActivity(
            id: id, priority: 200,
            leading: AnyView(Image(systemName: symbol).foregroundStyle(Theme.accent).accessibilityLabel("Display brightness")),
            trailing: AnyView(HStack(spacing: 5) {
                NotchBar(value: value).frame(width: 29).accessibilityHidden(true)
                Text(value.bnPercent)
                    .font(.system(size: 10, weight: .semibold)).monospacedDigit()
            })
        ), seconds: 1.5)
    }

    func notchView() -> AnyView { AnyView(DisplaysNotchView(module: self)) }
    func widgetView() -> AnyView? { AnyView(DisplaysWidget(module: self)) }
    func settingsView() -> AnyView? { AnyView(DisplaysSettings(module: self)) }

    func quickActions() -> [QuickAction] {
        [
            QuickAction(id: "displays.dimExternal", title: "Dim all external displays", symbol: "sun.min", keywords: ["brightness", "monitor"]) { [weak self] in
                guard let self else { return }
                for screen in self.screens where !screen.builtIn { self.dim(screen, to: min(self.dimLimit, 0.5)) }
            },
            QuickAction(id: "displays.resetDimming", title: "Reset display dimming", symbol: "sun.max", keywords: ["brightness", "monitor"]) { [weak self] in
                guard let self, self.timer != nil else { return }
                self.resetDimming()
                self.persistDimming()
            }
        ]
    }
}

private struct DisplaysNotchView: View {
    @ObservedObject var module: DisplaysModule

    var body: some View {
        VStack(spacing: 8) {
            NotchHeader("Displays", subtitle: module.screens.isEmpty ? nil : "\(module.screens.count) connected") {
                if module.showHUD {
                    NotchChip("HUD on", symbol: "sun.max.fill", tint: Theme.yellow)
                }
            } trailing: {
                NotchIconButton(symbol: "sun.min", size: 24, help: "Reset display dimming") {
                    for screen in module.screens { module.dim(screen, to: 0) }
                }
            }
            if module.screens.isEmpty {
                Text("No displays detected").font(.system(size: 11)).foregroundStyle(Theme.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if module.screens.count <= 2 {
                columns(fixedWidth: nil)
            } else {
                ScrollView(.horizontal, showsIndicators: false) { columns(fixedWidth: 260) }
            }
        }
    }

    private func columns(fixedWidth: CGFloat?) -> some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(Array(module.screens.enumerated()), id: \.element.id) { index, screen in
                if index > 0 { NotchVDivider() }
                column(screen)
                    .padding(.horizontal, 14)
                    .frame(width: fixedWidth)
                    .frame(maxWidth: fixedWidth == nil ? .infinity : nil, alignment: .topLeading)
            }
        }
    }

    private func column(_ screen: DisplaysScreen) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Image(systemName: screen.builtIn ? "laptopcomputer" : "display")
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.yellow)
                    .frame(width: 26, height: 26).background(Circle().fill(Theme.card))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 0) {
                    Text(module.displayName(screen)).font(.system(size: 12, weight: .bold)).lineLimit(1)
                        .notchHelp(module.displayName(screen))
                    Text(screen.builtIn ? "Built-in" : "External · software dimming")
                        .font(.system(size: 9)).foregroundStyle(Theme.secondary).lineLimit(1)
                }
            }
            if screen.builtIn {
                if let brightness = module.brightness {
                    control("Brightness", symbol: "sun.max.fill", value: brightness, range: 0...1) {
                        module.setBrightness($0, for: screen)
                    }
                } else {
                    Text("Hardware brightness unavailable").font(.system(size: 10)).foregroundStyle(Theme.secondary)
                }
                control("Extra dimming", symbol: "moon.fill", value: module.dimLevel(for: screen.id), range: 0...module.dimLimit) {
                    module.dim(screen, to: $0)
                }
            } else {
                control("Brightness", symbol: "sun.max.fill", value: 1 - module.dimLevel(for: screen.id),
                        range: (1 - module.dimLimit)...1) {
                    module.dim(screen, to: 1 - $0)
                }
            }
        }
    }

    private func control(_ label: String, symbol: String, value: Double, range: ClosedRange<Double>,
                         set: @escaping (Double) -> Void) -> some View {
        let fixed = range.lowerBound == range.upperBound
        return VStack(alignment: .leading, spacing: 2) {
            HStack {
                Label(label, systemImage: symbol).labelStyle(.titleAndIcon)
                    .font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.secondary).lineLimit(1)
                Spacer()
                Text(value.bnPercent)
                    .font(.system(size: 11, weight: .bold).monospacedDigit())
                    .accessibilityHidden(true)
            }
            Slider(value: Binding(get: { value }, set: set), in: fixed ? 0...1 : range) {
                Text(label)
            }
            .labelsHidden()
            .controlSize(.small)
            .disabled(fixed)
            .tint(.white)
            .accessibilityValue(value.bnPercent)
        }
    }
}

private struct DisplaysWidget: View {
    @ObservedObject var module: DisplaysModule
    @Environment(\.dashboardTitlesWidget) private var titled

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !titled { NotchLabel(text: "Brightness") }
            if let screen = module.builtIn, let value = module.brightness {
                Text(module.displayName(screen)).lineLimit(1)
                Label(value.bnPercent, systemImage: "sun.max.fill")
                    .foregroundStyle(Theme.accent)
                NotchBar(value: value)
            } else if module.builtIn == nil, let screen = module.screens.first {
                Text(module.displayName(screen)).lineLimit(1).notchHelp(module.displayName(screen))
                let level = 1 - module.dimLevel(for: screen.id)
                Label(level.bnPercent, systemImage: "sun.min.fill")
                    .foregroundStyle(Theme.accent)
                NotchBar(value: level)
                Text("Software dimming").font(.system(size: 9)).foregroundStyle(Theme.tertiary)
            } else {
                Text(module.screens.isEmpty ? "No displays" : "Brightness unavailable")
                    .foregroundStyle(Theme.secondary)
            }
        }
        .font(.system(size: 11))
    }
}

private struct DisplaysSettings: View {
    @ObservedObject var module: DisplaysModule

    var body: some View {
        Form {
            Section("Brightness") {
                Toggle("Show brightness HUD", isOn: $module.showHUD)
                Toggle("Remember software dimming between launches", isOn: $module.restoreDimming)
                Toggle("Keep dimming past the minimum brightness (built-in display)", isOn: $module.dimPastMinimum)
                LabeledContent("Shortcut step") {
                    Slider(value: $module.brightnessStep, in: 0.01...0.25, step: 0.01)
                        .accessibilityLabel("Brightness shortcut step")
                    Text(module.brightnessStep.bnPercent).monospacedDigit()
                }
                LabeledContent("Brightness up") {
                    ShortcutRecorder(key: DisplaysModule.upKey) { module.registerShortcut(DisplaysModule.upKey, direction: 1, shortcut: .some($0)) }
                }
                LabeledContent("Brightness down") {
                    ShortcutRecorder(key: DisplaysModule.downKey) { module.registerShortcut(DisplaysModule.downKey, direction: -1, shortcut: .some($0)) }
                }
                if module.shortcutUnavailable.contains(DisplaysModule.upKey) {
                    Text("“Brightness up” couldn’t be registered. It may be in use by macOS or another app.").foregroundStyle(.secondary)
                }
                if module.shortcutUnavailable.contains(DisplaysModule.downKey) {
                    Text("“Brightness down” couldn’t be registered. It may be in use by macOS or another app.").foregroundStyle(.secondary)
                }
                Text("Shortcuts act on the display under the pointer. The built-in panel uses the system brightness service (not a public API; if macOS changes it, only hardware brightness goes missing) and continues into software dimming at the minimum. External monitors use software dimming only: a black overlay, no hardware (DDC) control. Overlays disappear if Better Notch quits.")
                    .font(.caption).foregroundStyle(.secondary)
                LabeledContent("Maximum software dimming") {
                    Slider(value: $module.maxDim, in: 0...0.85)
                        .accessibilityLabel("Maximum software dimming")
                    Text(module.dimLimit.bnPercent)
                        .monospacedDigit()
                }
            }
            Section("Display names") {
                ForEach(module.screens) { screen in
                    TextField(screen.name, text: module.nameBinding(for: screen), prompt: Text(screen.name))
                }
                if module.screens.isEmpty {
                    Text("Connected displays appear here while the module is enabled.").foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }
}
