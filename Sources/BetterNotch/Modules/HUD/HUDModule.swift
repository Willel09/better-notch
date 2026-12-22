import Combine
import SwiftUI
import CoreAudio

@MainActor
final class HUDModule: NotchModule, ObservableObject {
    let id = "hud"
    let title = "Volume HUD"
    let symbol = "speaker.wave.2.fill"
    let category = ModuleCategory.media
    let summary = "Shows volume and output changes, with optional notification mirroring."
    let defaultEnabled = false
    let permissions: [PermissionKind] = []

    @AppStorage(prefKey("hud", "mirrorNotifications")) private var mirrorNotifications = false
    @AppStorage(prefKey("hud", "showNotificationsTab")) private var showNotificationsTab = true
    @AppStorage(prefKey("hud", "volumeHUD")) private var volumeHUD = true

    var hasNotchTab: Bool { mirrorNotifications && showNotificationsTab }
    var preferredHeight: CGFloat {
        let n = HUDNotificationCenter.shared.banners.count
        return n == 0 ? 100 : min(max(24 + 6 + CGFloat(n) * 42 + 4, 130), 260)
    }
    private var heightWatch: AnyCancellable?

    private var device: AudioObjectID = 0
    private var deviceListener: AudioObjectPropertyListenerBlock?
    private var volumeListener: AudioObjectPropertyListenerBlock?
    private var watched: [AudioObjectPropertyAddress] = []
    private var lastVolume: Float = -1
    private var lastMuted = false

    private static let virtualMainVolume: AudioObjectPropertySelector = 0x766D7663 // 'vmvc'

    private static func address(_ sel: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeOutput,
                                element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: element)
    }

    var tabIsEmpty: Bool { HUDNotificationCenter.shared.banners.isEmpty }
    private var tabWatch: AnyCancellable?

    func start() {
        tabWatch = NotchTabEmptyWatch.make(moduleID: "hud", isEmpty: { [weak self] in self?.tabIsEmpty ?? false }, publishers: [HUDNotificationCenter.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher()])
        heightWatch = NotchHeightWatch.make(moduleID: "hud", height: { [weak self] in self?.preferredHeight ?? 100 }, publishers: [HUDNotificationCenter.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher()])
        guard deviceListener == nil else { return }
        if mirrorNotifications { HUDNotificationCenter.shared.start() }
        var addr = Self.address(kAudioHardwarePropertyDefaultOutputDevice, scope: kAudioObjectPropertyScopeGlobal)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated { self?.defaultDeviceChanged() }
        }
        deviceListener = block
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, DispatchQueue.main, block)
        bind(announce: false)
    }

    func stop() {
        tabWatch = nil
        heightWatch = nil
        unbind()
        if let b = deviceListener {
            var addr = Self.address(kAudioHardwarePropertyDefaultOutputDevice, scope: kAudioObjectPropertyScopeGlobal)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, DispatchQueue.main, b)
        }
        deviceListener = nil
        lastVolume = -1; lastMuted = false
        LiveActivityCenter.shared.remove("hud")
        LiveActivityCenter.shared.remove("hud.notifications")
        HUDNotificationCenter.shared.stop()
    }

    func notchView() -> AnyView { AnyView(HUDNotificationsView()) }

    func settingsView() -> AnyView? { AnyView(HUDSettingsView(module: self)) }

    fileprivate func setMirroring(_ on: Bool) {
        if on {
            if !AXIsProcessTrusted() { Permissions.request(.accessibility) }
            mirrorNotifications = AXIsProcessTrusted()
            if mirrorNotifications, deviceListener != nil { HUDNotificationCenter.shared.start() }
        } else {
            mirrorNotifications = false
            HUDNotificationCenter.shared.stop()
        }
        objectWillChange.send()
        ModuleRegistry.shared.objectWillChange.send()
    }

    func quickActions() -> [QuickAction] {
        var list = [QuickAction(id: "hud.volume", title: "Volume HUD", symbol: "speaker.wave.2.fill",
                                keywords: ["volume", "hud", "overlay"],
                                isOn: { [weak self] in self?.volumeHUD ?? false },
                                perform: { [weak self] in guard let self else { return }; self.volumeHUD.toggle(); self.objectWillChange.send() }),
                    QuickAction(id: "hud.mirror", title: "Notification Mirroring", symbol: "bell.badge",
                                keywords: ["notifications", "banners", "hud"],
                                isOn: { [weak self] in self?.mirrorNotifications ?? false },
                                perform: { [weak self] in guard let self else { return }; self.setMirroring(!self.mirrorNotifications) })]
        if mirrorNotifications {
            list.append(QuickAction(id: "hud.mark", title: "Mark Notifications Read", symbol: "checkmark.circle",
                                    keywords: ["notifications", "read"], perform: { HUDNotificationCenter.shared.markAllRead() }))
            list.append(QuickAction(id: "hud.clear", title: "Clear Notifications", symbol: "trash",
                                    keywords: ["notifications", "clear"], perform: { HUDNotificationCenter.shared.clear() }))
            if showNotificationsTab {
                list.append(QuickAction(id: "hud.open", title: "Show Notifications", symbol: "bell",
                                        keywords: ["notifications", "banners"], perform: { Notch.open(tab: "hud") }))
            }
        }
        return list
    }

    private func unbind() {
        if let b = volumeListener, device != 0 {
            for var a in watched { AudioObjectRemovePropertyListenerBlock(device, &a, DispatchQueue.main, b) }
        }
        volumeListener = nil; watched = []; device = 0
    }

    private func defaultDevice() -> AudioObjectID {
        var addr = Self.address(kAudioHardwarePropertyDefaultOutputDevice, scope: kAudioObjectPropertyScopeGlobal)
        var dev = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev)
        return dev
    }

    private func bind(announce: Bool) {
        unbind()
        let dev = defaultDevice()
        guard dev != 0 else { return }
        device = dev
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated { self?.volumeChanged() }
        }
        volumeListener = block
        let candidates: [AudioObjectPropertyAddress] = [
            Self.address(Self.virtualMainVolume),
            Self.address(kAudioDevicePropertyVolumeScalar),
            Self.address(kAudioDevicePropertyVolumeScalar, element: 1),
            Self.address(kAudioDevicePropertyVolumeScalar, element: 2),
            Self.address(kAudioDevicePropertyMute),
            Self.address(kAudioDevicePropertyMute, element: 1),
        ]
        for var a in candidates {
            if AudioObjectHasProperty(dev, &a) {
                if AudioObjectAddPropertyListenerBlock(dev, &a, DispatchQueue.main, block) == noErr { watched.append(a) }
            }
        }
        lastVolume = readVolume(dev) ?? -1
        lastMuted = readMute(dev)
        if announce, volumeHUD { flashDevice(dev) }
    }

    private func readVolume(_ dev: AudioObjectID) -> Float? {
        for var a in [Self.address(Self.virtualMainVolume), Self.address(kAudioDevicePropertyVolumeScalar)] {
            if AudioObjectHasProperty(dev, &a) {
                var v = Float32(0); var size = UInt32(4)
                if AudioObjectGetPropertyData(dev, &a, 0, nil, &size, &v) == noErr { return v }
            }
        }
        var vals: [Float] = []
        for ch: UInt32 in [1, 2] {
            var a = Self.address(kAudioDevicePropertyVolumeScalar, element: ch)
            if AudioObjectHasProperty(dev, &a) {
                var v = Float32(0); var size = UInt32(4)
                if AudioObjectGetPropertyData(dev, &a, 0, nil, &size, &v) == noErr { vals.append(v) }
            }
        }
        return vals.isEmpty ? nil : vals.reduce(0, +) / Float(vals.count)
    }

    private func readMute(_ dev: AudioObjectID) -> Bool {
        for el: UInt32 in [kAudioObjectPropertyElementMain, 1] {
            var a = Self.address(kAudioDevicePropertyMute, element: el)
            if AudioObjectHasProperty(dev, &a) {
                var m = UInt32(0); var size = UInt32(4)
                if AudioObjectGetPropertyData(dev, &a, 0, nil, &size, &m) == noErr { return m != 0 }
            }
        }
        return false
    }

    private func deviceName(_ dev: AudioObjectID) -> String {
        var a = Self.address(kAudioObjectPropertyName, scope: kAudioObjectPropertyScopeGlobal)
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let st = withUnsafeMutablePointer(to: &name) { AudioObjectGetPropertyData(dev, &a, 0, nil, &size, $0) }
        guard st == noErr, let n = name else { return "Output" }
        return n.takeRetainedValue() as String
    }

    private func defaultDeviceChanged() { bind(announce: true) }

    private func volumeChanged() {
        guard device != 0, volumeHUD else { return }
        let v = readVolume(device) ?? lastVolume
        let m = readMute(device)
        guard v != lastVolume || m != lastMuted else { return }
        lastVolume = v; lastMuted = m
        let level = m ? 0 : Double(max(v, 0))
        let icon = m || level == 0 ? "speaker.slash.fill" : (level < 0.34 ? "speaker.wave.1.fill" : (level < 0.67 ? "speaker.wave.2.fill" : "speaker.wave.3.fill"))
        LiveActivityCenter.shared.flash(LiveActivity(
            id: "hud", priority: 200,
            leading: AnyView(Image(systemName: icon).font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 26, height: 26)),
            trailing: AnyView(HStack(spacing: 5) {
                NotchBar(value: level, tint: .white, height: 4).frame(width: 34)
                Text("\(Int((level * 100).rounded()))%").font(.system(size: 10, weight: .semibold).monospacedDigit()).foregroundStyle(.white)
            })), seconds: 1.5)
    }

    private func flashDevice(_ dev: AudioObjectID) {
        let name = deviceName(dev)
        LiveActivityCenter.shared.flash(LiveActivity(
            id: "hud", priority: 200,
            leading: AnyView(Image(systemName: "hifispeaker.fill").font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 26, height: 26)),
            trailing: AnyView(Text(name).font(.system(size: 10, weight: .semibold)).foregroundStyle(.white).lineLimit(1)
                .frame(maxWidth: 78, alignment: .leading))), seconds: 1.5)
    }
}

private struct HUDSettingsView: View {
    let module: HUDModule
    @AppStorage(prefKey("hud", "mirrorNotifications")) private var mirror = false
    @AppStorage(prefKey("hud", "showNotificationsTab")) private var showTab = true
    @AppStorage(prefKey("hud", "volumeHUD")) private var volumeHUD = true
    @ObservedObject private var center = HUDNotificationCenter.shared

    var body: some View {
        Form {
            Section("Volume") {
                Toggle("Show volume and output changes beside the notch", isOn: $volumeHUD)
            }
            Section {
                Toggle("Mirror notification banners", isOn: Binding(get: { mirror }, set: { module.setMirroring($0) }))
                if !mirror, !Permissions.isGranted(.accessibility) {
                    Text("Turning this on asks for Accessibility access. If the switch stays off, allow Better Notch in System Settings › Privacy & Security › Accessibility, then try again.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if mirror {
                    Toggle("Show a Notifications tab", isOn: $showTab)
                    LabeledContent("Status", value: center.status)
                    HStack {
                        Button("Mark all read") { center.markAllRead() }
                        Button("Clear now") { center.clear() }
                    }
                }
            } header: {
                Text("Notifications (opt-in)")
            } footer: {
                Text("Reads banners as they appear on screen through the public Accessibility API. Nothing is saved to disk or sent anywhere; items live in memory and are cleared on lock, sleep or when turned off. The notch strip only shows a generic bell and a count. Codes, long numbers and tokens are masked in the tab. macOS only exposes a banner's actions while it is visible, and Do Not Disturb or Focus hides banners entirely, so those can't be mirrored. Needs Accessibility access.")
            }
        }
        .formStyle(.grouped)
    }
}
