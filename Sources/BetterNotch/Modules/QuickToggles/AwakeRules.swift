import SwiftUI
import IOKit.ps

/// Separate assertion so an expiring manual timer cannot cancel an active rule.
@MainActor
final class AwakeRules: ObservableObject {
    @AppStorage(prefKey("toggles", "onPower")) var onPower = false { didSet { objectWillChange.send(); configure() } }
    @AppStorage(prefKey("toggles", "external")) var external = false { didSet { objectWillChange.send(); configure() } }
    @AppStorage(prefKey("toggles", "awakeApps")) private var apps = "" { didSet { objectWillChange.send(); configure() } }
    @Published private(set) var reason: String?
    private var running = false
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var powerSource: CFRunLoopSource?
    private var assertion: NSObjectProtocol?
    var bundles: [String] { apps.split(separator: ",").map(String.init) }

    func set(_ id: String, enabled: Bool) {
        var next = bundles.filter { $0 != id }
        if enabled { next.append(id) }
        apps = next.joined(separator: ",")
    }

    func start() { running = true; configure() }
    func stop() { running = false; configure() }

    private func configure() {
        for (center, token) in observers { center.removeObserver(token) }
        observers.removeAll()
        if let powerSource { CFRunLoopSourceInvalidate(powerSource) }
        powerSource = nil
        guard running else { update(); return }
        func watch(_ center: NotificationCenter, _ name: Notification.Name) {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.update() }
            }
            observers.append((center, token))
        }
        if external { watch(.default, NSApplication.didChangeScreenParametersNotification) }
        if !bundles.isEmpty {
            watch(NSWorkspace.shared.notificationCenter, NSWorkspace.didLaunchApplicationNotification)
            watch(NSWorkspace.shared.notificationCenter, NSWorkspace.didTerminateApplicationNotification)
        }
        if onPower {
            powerSource = IOPSNotificationCreateRunLoopSource({ context in
                guard let context else { return }
                let rules = Unmanaged<AwakeRules>.fromOpaque(context).takeUnretainedValue()
                MainActor.assumeIsolated { rules.update() }
            }, Unmanaged.passUnretained(self).toOpaque())?.takeRetainedValue()
            if let powerSource { CFRunLoopAddSource(CFRunLoopGetMain(), powerSource, .commonModes) }
        }
        update()
    }

    private func update() {
        var next: String?
        if running {
            if external && NSScreen.screens.contains(where: { $0.displayID.map { CGDisplayIsBuiltin($0) == 0 } ?? false }) {
                next = "External display"
            } else if onPower, let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
                      IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? == kIOPSACPowerValue {
                next = "Power adapter"
            } else if let id = bundles.first(where: { !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty }) {
                next = id
            }
        }
        guard reason != next else { return }
        if let assertion { ProcessInfo.processInfo.endActivity(assertion) }
        assertion = nil
        reason = next
        let key = "toggles.automaticAwake"
        if let next {
            assertion = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled, reason: "Better Notch: \(next)")
            LiveActivityCenter.shared.set(.init(id: key, priority: 4, leading: AnyView(Image(systemName: "cup.and.saucer.fill")), trailing: AnyView(Text("Auto").font(.caption))))
        } else { LiveActivityCenter.shared.remove(key) }
    }
}

struct AwakeRuleSettings: View {
    @ObservedObject var rules: AwakeRules
    var body: some View {
        Toggle("While connected to power", isOn: $rules.onPower)
        Toggle("While using an external display", isOn: $rules.external)
        Menu("While an app is running…") {
            ForEach(NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0 != .current }, id: \.processIdentifier) { app in
                if let id = app.bundleIdentifier {
                    Button(app.localizedName ?? id) { rules.set(id, enabled: true) }
                }
            }
        }
        ForEach(rules.bundles, id: \.self) { id in
            LabeledContent(id) { Button("Remove") { rules.set(id, enabled: false) } }
        }
        if let reason = rules.reason { Text("Keeping awake automatically: \(reason)").foregroundStyle(.secondary) }
        Text("Rules prevent idle sleep independently of the manual timer. Closing the lid can still put your Mac to sleep.").font(.caption)
    }
}
