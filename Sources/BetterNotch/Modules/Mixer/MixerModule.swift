import AppKit
import Carbon.HIToolbox
import SwiftUI

@MainActor
final class MixerModule: NotchModule, ObservableObject {
    let id = "mixer"
    let title = "Sound"
    let symbol = "slider.horizontal.3"
    let category = ModuleCategory.media
    let summary = "Output and input switching, per-device volume and mic mute."
    let hasNotchTab = true
    let preferredHeight: CGFloat = 178

    @Published fileprivate private(set) var state = MixerAudioState()
    @Published fileprivate private(set) var shortcutUnavailable = false
    @AppStorage(prefKey("mixer", "lowerSpeakerVolume")) fileprivate var lowerSpeakerVolume = false {
        didSet { pushConfig() }
    }
    @AppStorage(prefKey("mixer", "speakerVolume")) fileprivate var speakerVolume = 0.25 {
        didSet { pushConfig() }
    }
    // Headphone protection (opt in).
    @AppStorage(prefKey("mixer", "headphoneProtection")) fileprivate var headphoneProtection = false {
        didSet { pushConfig() }
    }
    @AppStorage(prefKey("mixer", "headphoneVolume")) fileprivate var headphoneVolume = 0.6 {
        didSet { pushConfig() }
    }
    @AppStorage(prefKey("mixer", "headphoneEnforce")) fileprivate var headphoneEnforce = false {
        didSet { pushConfig() }
    }
    // Preferred devices (opt in).
    @AppStorage(prefKey("mixer", "keepPreferredInput")) fileprivate var keepPreferredInput = false {
        didSet { pushConfig() }
    }
    @AppStorage(prefKey("mixer", "preferredInputUID")) fileprivate var preferredInputUID = "" {
        didSet { pushConfig() }
    }
    @AppStorage(prefKey("mixer", "keepPreferredOutput")) fileprivate var keepPreferredOutput = false {
        didSet { pushConfig() }
    }
    @AppStorage(prefKey("mixer", "preferredOutputUID")) fileprivate var preferredOutputUID = "" {
        didSet { pushConfig() }
    }
    @AppStorage(prefKey("mixer", "volumeStep")) fileprivate var volumeStep = 0.05
    @AppStorage(prefKey("mixer", "perAppVolume")) fileprivate var perAppVolume = false {
        didSet {
            if !perAppVolume { resetAppVolumes() }
            objectWillChange.send()
        }
    }

    fileprivate static let shortcutKey = prefKey("mixer", "micMuteShortcut")
    fileprivate static let defaultShortcut = Shortcut(keyCode: UInt32(kVK_ANSI_M),
                                                       modifiers: NSEvent.ModifierFlags([.control, .option]).rawValue)
    /// Extra output shortcuts: no defaults, user opts in by recording one.
    fileprivate enum Extra: String, CaseIterable {
        case outputMute, nextOutput, volumeUp, volumeDown

        var title: String {
            switch self {
            case .outputMute: return "Mute output"
            case .nextOutput: return "Next output device"
            case .volumeUp: return "Volume up"
            case .volumeDown: return "Volume down"
            }
        }
        var key: String { prefKey("mixer", "shortcut.\(rawValue)") }
    }
    @Published fileprivate private(set) var appGains: [String: Double] = [:]
    @Published fileprivate private(set) var appError: String?
    private let audio = MixerAudio()
    private let appVolume = MixerAppVolume()
    private var hotKey: HotKey?
    private var extraKeys: [Extra: HotKey] = [:]
    @Published fileprivate private(set) var extraUnavailable: Set<String> = []
    private var session: UUID?
    private var appTimer: Timer?
    private var config: MixerAudioConfig {
        MixerAudioConfig(
            speakerLimit: lowerSpeakerVolume ? speakerVolume : nil,
            headphoneLimit: headphoneProtection ? headphoneVolume : nil,
            enforceHeadphoneLimit: headphoneProtection && headphoneEnforce,
            preferredInputUID: keepPreferredInput && !preferredInputUID.isEmpty ? preferredInputUID : nil,
            preferredOutputUID: keepPreferredOutput && !preferredOutputUID.isEmpty ? preferredOutputUID : nil)
    }

    private func pushConfig() { audio.setConfig(config) }

    func start() {
        guard session == nil else { return }
        let session = UUID()
        self.session = session
        registerShortcut(Shortcut.load(Self.shortcutKey, default: Self.defaultShortcut))
        for extra in Extra.allCases { registerExtra(extra, Shortcut.load(extra.key, default: nil)) }
        audio.start(config: config) { [weak self] state in
            DispatchQueue.main.async {
                guard let self, self.session == session else { return }
                self.receive(state)
            }
        }
    }

    func stop() {
        session = nil
        hotKey = nil
        extraKeys.removeAll()
        extraUnavailable = []
        shortcutUnavailable = false
        resetAppVolumes()
        audio.stop()
        state = MixerAudioState()
        LiveActivityCenter.shared.remove(id)
    }

    fileprivate func registerShortcut(_ shortcut: Shortcut?) {
        hotKey = nil
        shortcutUnavailable = false
        guard session != nil, let shortcut else { return }
        hotKey = HotKey(keyCode: shortcut.keyCode, modifiers: shortcut.flags) { [weak self] in
            self?.audio.toggleMicMute()
        }
        shortcutUnavailable = hotKey == nil
    }

    fileprivate func registerExtra(_ extra: Extra, _ shortcut: Shortcut?) {
        extraKeys[extra] = nil
        extraUnavailable.remove(extra.rawValue)
        guard session != nil, let shortcut else { return }
        let key = HotKey(keyCode: shortcut.keyCode, modifiers: shortcut.flags) { [weak self] in
            guard let self else { return }
            switch extra {
            case .outputMute: self.audio.toggleOutputMute()
            case .nextOutput: self.audio.nextOutput()
            case .volumeUp: self.audio.adjustOutputVolume(by: self.volumeStep)
            case .volumeDown: self.audio.adjustOutputVolume(by: -self.volumeStep)
            }
        }
        extraKeys[extra] = key
        if key == nil { extraUnavailable.insert(extra.rawValue) }
    }

    // MARK: Per-app volume

    fileprivate var perAppAvailability: MixerAppVolume.Availability { MixerAppVolume.availability }
    /// Sliders only appear when taps can actually be created in this build.
    fileprivate var perAppActive: Bool { perAppVolume && perAppAvailability == .available }

    fileprivate func appGain(_ id: String) -> Double { appGains[id] ?? 1 }

    fileprivate func setAppGain(_ gain: Double, for app: MixerPlayingApp) {
        guard perAppActive, session != nil else { return }
        let gain = min(1, max(0, gain))
        appGains[app.id] = gain >= 0.999 ? nil : gain
        startAppTimer()
        Task { _ = await playingApps() }
    }

    private func startAppTimer() {
        guard appTimer == nil, !appGains.isEmpty else { return }
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.appGains.isEmpty { self.appTimer?.invalidate(); self.appTimer = nil; return }
                _ = await self.playingApps()
            }
        }
        appTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func resetAppVolumes() {
        appTimer?.invalidate()
        appTimer = nil
        appGains = [:]
        appError = nil
        appVolume.stopAll()
    }

    private func receive(_ state: MixerAudioState) {
        let muteChanged = self.state.micMuted != state.micMuted || self.state.micMuteLimited != state.micMuteLimited
        self.state = state
        guard muteChanged else { return }
        if state.micMuted {
            LiveActivityCenter.shared.set(LiveActivity(
                id: id, priority: 75,
                leading: AnyView(Image(systemName: "mic.slash.fill").foregroundStyle(.red)
                    .accessibilityLabel(state.micMuteLimited ? "Mic mute limited" : "Mic muted")),
                trailing: AnyView(Text(state.micMuteLimited ? "Mic limited" : "Mic muted").font(.system(size: 10, weight: .semibold)))
            ))
        } else {
            LiveActivityCenter.shared.remove(id)
        }
    }

    fileprivate func select(_ device: MixerDevice, direction: MixerDirection) { audio.select(device, direction: direction) }
    fileprivate func toggleMicMute() { audio.toggleMicMute() }
    fileprivate func toggleOutputMute() { audio.toggleOutputMute() }

    fileprivate func setVolume(_ value: Double, direction: MixerDirection, deviceID: UInt32) {
        audio.setVolume(value, direction: direction, deviceID: deviceID)
    }

    fileprivate func playingApps() async -> [MixerPlayingApp]? {
        let session = session
        let processes = await withCheckedContinuation { continuation in
            audio.activeProcesses { continuation.resume(returning: $0) }
        }
        guard self.session == session, let processes else { return nil }
        let runningApps = NSWorkspace.shared.runningApplications
        var apps: [String: MixerPlayingApp] = [:]
        var targets: [String: Set<UInt32>] = [:]
        for process in processes where process.pid != getpid() {
            let processApp = runningApps.first { $0.processIdentifier == process.pid }
            let owner = processApp?.bundleURL.flatMap { bundle in
                runningApps.filter { candidate in
                    candidate.activationPolicy != .prohibited &&
                        candidate.bundleURL.map { bundle.path.hasPrefix($0.path + "/") } == true
                }.max { ($0.bundleURL?.path.count ?? 0) < ($1.bundleURL?.path.count ?? 0) }
            }
            let app = owner ?? processApp ?? runningApps.first { process.bundleID != nil && $0.bundleIdentifier == process.bundleID }
            // Hide daemons and helpers (PowerChime, coreaudiod clients…): only apps with a Dock icon,
            // or menu-bar apps installed outside /System, are listed. Taps still cover every process.
            let listed = app.map { candidate in
                candidate.activationPolicy == .regular ||
                    (candidate.activationPolicy == .accessory && candidate.bundleURL?.path.hasPrefix("/System/") == false)
            } ?? false
            let key = app?.bundleIdentifier ?? process.bundleID ?? "pid:\(process.pid)"
            let name = app?.localizedName ?? process.bundleID ?? "Audio process \(process.pid)"
            targets[key, default: []].insert(process.objectID)
            let running = process.running || apps[key]?.running == true
            if listed || appGains[key] != nil {
                apps[key] = MixerPlayingApp(id: key, name: name, icon: app?.icon, running: running)
            }
        }
        if perAppActive {
            let gains = appGains
            appVolume.reconcile(gains: gains,
                                targets: targets.map { MixerAppVolume.Target(key: $0.key, processes: Array($0.value)) },
                                outputUID: state.output?.uid) { [weak self] error in
                guard let self, self.session == session else { return }
                if self.appError != error { self.appError = error }
                if error != nil { self.appGains = [:] }
            }
        }
        return apps.values
            .filter { $0.running || appGains[$0.id] != nil }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func notchView() -> AnyView { AnyView(MixerView(module: self)) }
    func widgetView() -> AnyView? { AnyView(MixerWidget(module: self)) }
    func settingsView() -> AnyView? { AnyView(MixerSettings(module: self)) }

    func quickActions() -> [QuickAction] {
        [
            QuickAction(id: "mixer.micMute", title: "Mic Mute", symbol: "mic.slash.fill",
                        keywords: ["microphone", "input"], isOn: { [weak self] in self?.state.micMuted == true },
                        perform: { [weak self] in self?.toggleMicMute() }),
            QuickAction(id: "mixer.outputMute", title: "Mute Output", symbol: "speaker.slash.fill",
                        keywords: ["speaker", "volume", "sound"], isOn: { [weak self] in self?.state.outputMuted == true },
                        perform: { [weak self] in self?.toggleOutputMute() }),
            QuickAction(id: "mixer.nextOutput", title: "Next Audio Output", symbol: "speaker.wave.2",
                        keywords: ["speaker", "headphones", "sound"], perform: { [weak self] in self?.audio.nextOutput() })
        ]
    }
}

private struct MixerPlayingApp: Identifiable {
    let id: String
    let name: String
    let icon: NSImage?
    var running = true
}

private struct MixerView: View {
    @ObservedObject var module: MixerModule
    @State private var apps: [MixerPlayingApp]?

    var body: some View {
        VStack(spacing: 5) {
            HStack(spacing: 8) {
                deviceCard(.output)
                deviceCard(.input)
                appsCard
            }
            if let message = status {
                Text(message).font(.system(size: 10)).foregroundStyle(.orange).lineLimit(2).help(message)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .task {
            guard #available(macOS 14.2, *) else { return }
            while !Task.isCancelled {
                let result = await module.playingApps()
                guard !Task.isCancelled else { return }
                apps = result
                do { try await Task.sleep(for: .milliseconds(1500)) } catch { return }
            }
        }
    }

    private var status: String? {
        if let error = module.state.error ?? module.appError { return error }
        guard module.state.micMuteLimited else { return nil }
        return module.state.micMuted ? "Mic mute isn’t available on every input channel." : "Some input levels couldn’t be restored yet."
    }

    private func deviceCard(_ direction: MixerDirection) -> some View {
        let isOutput = direction == .output
        let label = isOutput ? "Output" : "Input"
        let devices = isOutput ? module.state.outputs : module.state.inputs
        let selected = isOutput ? module.state.outputID : module.state.inputID
        let volume = isOutput ? module.state.outputVolume : module.state.inputVolume
        let muted = isOutput ? module.state.outputMuted : module.state.micMuted
        let muteLabel = isOutput ? (muted ? "Unmute Output" : "Mute Output") : (muted ? "Unmute Mic" : "Mute Mic")

        return NotchCard {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    NotchLabel(text: label)
                    Spacer()
                    Button {
                        isOutput ? module.toggleOutputMute() : module.toggleMicMute()
                    } label: {
                        let icon = isOutput ? (muted ? "speaker.slash.fill" : "speaker.wave.2.fill") : (muted ? "mic.slash.fill" : "mic.fill")
                        Label(isOutput ? muteLabel : "Mic Mute", systemImage: icon)
                            .labelStyle(isOutput ? MixerMuteLabelStyle.icon : MixerMuteLabelStyle.text)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(muted ? Color.red : Color.white)
                            .padding(6)
                            .background(Theme.cardHover, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(isOutput && !module.state.canMuteOutput)
                    .accessibilityLabel(muteLabel)
                    .help(muteLabel)
                }

                if let volume {
                    HStack(spacing: 6) {
                        Slider(value: Binding(get: {
                            (isOutput ? module.state.outputVolume : module.state.inputVolume) ?? volume
                        }, set: {
                            module.setVolume($0, direction: direction, deviceID: selected)
                        }), in: 0...1)
                        .tint(Theme.accent)
                        .controlSize(.small)
                        .accessibilityLabel("\(label) volume")
                        Text(volume.formatted(.percent.precision(.fractionLength(0))))
                            .font(.system(size: 10).monospacedDigit())
                            .foregroundStyle(Theme.secondary)
                    }
                    .disabled(muted)
                } else {
                    Text("No volume control").font(.system(size: 10)).foregroundStyle(Theme.secondary)
                }

                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(devices) { device in
                            MixerDeviceRow(device: device, isSelected: device.id == selected) {
                                module.select(device, direction: direction)
                            }
                        }
                        if devices.isEmpty {
                            Text("No \(label.lowercased()) devices").font(.system(size: 11)).foregroundStyle(Theme.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
        }
    }

    private var appsCard: some View {
        NotchCard {
            VStack(alignment: .leading, spacing: 9) {
                NotchLabel(text: "Playing audio")
                if let apps, !apps.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 7) {
                            ForEach(apps) { app in
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        if let icon = app.icon {
                                            Image(nsImage: icon).resizable().frame(width: 16, height: 16).accessibilityHidden(true)
                                        } else {
                                            Image(systemName: "waveform").frame(width: 16).accessibilityHidden(true)
                                        }
                                        Text(app.name).lineLimit(1).help(app.name)
                                        Spacer(minLength: 0)
                                        if module.perAppActive {
                                            Text(module.appGain(app.id).formatted(.percent.precision(.fractionLength(0))))
                                                .font(.system(size: 9).monospacedDigit()).foregroundStyle(Theme.tertiary)
                                        }
                                    }
                                    if module.perAppActive {
                                        Slider(value: Binding(get: { module.appGain(app.id) },
                                                              set: { module.setAppGain($0, for: app) }), in: 0...1)
                                            .controlSize(.mini).tint(Theme.accent)
                                            .accessibilityLabel("\(app.name) volume")
                                    }
                                }
                                .font(.system(size: 11))
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else {
                    Text(apps == nil ? "Audio activity unavailable" : "No active audio streams")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.secondary)
                    if apps != nil, module.perAppAvailability == .available, !module.perAppVolume {
                        Text("Turn on per-app volume in Settings to get a slider per app.")
                            .font(.system(size: 10)).foregroundStyle(Theme.tertiary)
                    }
                }
            }
        }
    }
}

private struct MixerDeviceRow: View {
    let device: MixerDevice
    let isSelected: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: device.symbol).frame(width: 14).accessibilityHidden(true)
                Text(device.name).lineLimit(1)
                Spacer(minLength: 0)
                if isSelected { Image(systemName: "checkmark").foregroundStyle(Theme.accent).accessibilityHidden(true) }
            }
            .font(.system(size: 11))
            .foregroundStyle(device.selectable ? Color.white : Theme.tertiary)
            .padding(.horizontal, 4)
            .frame(minHeight: 25)
            .background(isSelected || (hover && device.selectable) ? Theme.cardHover : .clear, in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .disabled(!device.selectable || isSelected)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .help(device.selectable ? device.name : "\(device.name) can’t be used as the default device")
    }
}

private enum MixerMuteLabelStyle: LabelStyle {
    case icon, text

    func makeBody(configuration: Configuration) -> some View {
        switch self {
        case .icon: configuration.icon
        case .text: HStack(spacing: 4) { configuration.icon; configuration.title }
        }
    }
}

private struct MixerWidget: View {
    @ObservedObject var module: MixerModule

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Output", systemImage: module.state.outputMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.accent)
            Text(module.state.output?.name ?? "No audio output")
                .font(.system(size: 12, weight: .semibold)).lineLimit(2).help(module.state.output?.name ?? "")
            if let volume = module.state.outputVolume {
                Text(module.state.outputMuted ? "Muted" : volume.formatted(.percent.precision(.fractionLength(0))))
                    .font(.system(size: 11).monospacedDigit()).foregroundStyle(Theme.secondary)
                NotchBar(value: module.state.outputMuted ? 0 : volume).accessibilityHidden(true)
            } else if module.state.output != nil {
                Text("Volume unavailable").font(.system(size: 11)).foregroundStyle(Theme.secondary)
            }
        }
    }
}

private struct MixerSettings: View {
    @ObservedObject var module: MixerModule

    private func devicePicker(_ title: String, selection: Binding<String>, devices: [MixerDevice]) -> some View {
        Picker(title, selection: selection) {
            Text("None").tag("")
            ForEach(devices) { Text($0.name).tag($0.uid) }
            if !selection.wrappedValue.isEmpty, !devices.contains(where: { $0.uid == selection.wrappedValue }) {
                Text("Disconnected device").tag(selection.wrappedValue)
            }
        }
    }

    var body: some View {
        Form {
            Section("Output") {
                Toggle("Lower volume when switching from headphones or Bluetooth to built-in speakers", isOn: $module.lowerSpeakerVolume)
                LabeledContent("Speaker volume limit") {
                    Slider(value: $module.speakerVolume, in: 0...1, step: 0.05)
                        .accessibilityLabel("Speaker volume limit")
                    Text(module.speakerVolume.formatted(.percent.precision(.fractionLength(0))))
                        .monospacedDigit().frame(minWidth: 42, alignment: .trailing)
                }
                .disabled(!module.lowerSpeakerVolume)
                Toggle("Headphone protection", isOn: $module.headphoneProtection)
                LabeledContent("Headphone volume limit") {
                    Slider(value: $module.headphoneVolume, in: 0...1, step: 0.05)
                        .accessibilityLabel("Headphone volume limit")
                    Text(module.headphoneVolume.formatted(.percent.precision(.fractionLength(0))))
                        .monospacedDigit().frame(minWidth: 42, alignment: .trailing)
                }
                .disabled(!module.headphoneProtection)
                Toggle("Keep headphones under the limit at all times", isOn: $module.headphoneEnforce)
                    .disabled(!module.headphoneProtection)
                Text("Headphone protection lowers the volume when headphones or Bluetooth devices connect; “Keep headphones under the limit” also caps every later change, including from this app. Nothing is changed unless you turn these on.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Keep a preferred output selected", isOn: $module.keepPreferredOutput)
                devicePicker("Preferred output", selection: $module.preferredOutputUID, devices: module.state.outputs)
                    .disabled(!module.keepPreferredOutput)
            }
            Section("Output shortcuts") {
                ForEach(MixerModule.Extra.allCases, id: \.self) { extra in
                    LabeledContent(extra.title) {
                        ShortcutRecorder(key: extra.key, onChange: { module.registerExtra(extra, $0) })
                    }
                    if module.extraUnavailable.contains(extra.rawValue) {
                        Text("“\(extra.title)” couldn’t be registered. It may be in use by macOS or another app.").foregroundStyle(.secondary)
                    }
                }
                LabeledContent("Volume step") {
                    Slider(value: $module.volumeStep, in: 0.01...0.25, step: 0.01)
                        .accessibilityLabel("Volume step")
                    Text(module.volumeStep.formatted(.percent.precision(.fractionLength(0))))
                        .monospacedDigit().frame(minWidth: 42, alignment: .trailing)
                }
            }
            Section("Per-app volume") {
                Toggle("Control volume of individual apps", isOn: $module.perAppVolume)
                    .disabled(module.perAppAvailability != .available)
                if let message = module.perAppAvailability.message {
                    Text(message).font(.caption).foregroundStyle(.orange)
                }
                Text("Uses macOS audio taps (macOS 14.2+). The first time you move an app’s slider, macOS asks for System Audio Recording access. Audio is only passed through, never saved. Levels reset when this module stops or the app quits.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Microphone") {
                Toggle("Keep a preferred microphone selected", isOn: $module.keepPreferredInput)
                devicePicker("Preferred microphone", selection: $module.preferredInputUID, devices: module.state.inputs)
                    .disabled(!module.keepPreferredInput)
                LabeledContent("Mic Mute shortcut") {
                    ShortcutRecorder(key: MixerModule.shortcutKey, defaultShortcut: MixerModule.defaultShortcut,
                                     onChange: module.registerShortcut)
                }
                if module.shortcutUnavailable {
                    Text("The shortcut couldn’t be registered. It may be in use by macOS or another app; try another combination.").foregroundStyle(.secondary)
                }
                Text("Muting turns the input gain down (or uses the hardware mute) and restores it when you unmute, switch off this module or quit.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
