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
    let preferredHeight: CGFloat = 216

    @Published fileprivate private(set) var state = MixerAudioState()
    @Published fileprivate private(set) var shortcutUnavailable = false
    @AppStorage(prefKey("mixer", "lowerSpeakerVolume")) fileprivate var lowerSpeakerVolume = false {
        didSet { audio.setSpeakerLimit(speakerLimit) }
    }
    @AppStorage(prefKey("mixer", "speakerVolume")) fileprivate var speakerVolume = 0.25 {
        didSet { audio.setSpeakerLimit(speakerLimit) }
    }

    fileprivate static let shortcutKey = prefKey("mixer", "micMuteShortcut")
    fileprivate static let defaultShortcut = Shortcut(keyCode: UInt32(kVK_ANSI_M),
                                                       modifiers: NSEvent.ModifierFlags([.control, .option]).rawValue)
    private let audio = MixerAudio()
    private var hotKey: HotKey?
    private var session: UUID?
    private var speakerLimit: Double? { lowerSpeakerVolume ? speakerVolume : nil }

    func start() {
        guard session == nil else { return }
        let session = UUID()
        self.session = session
        registerShortcut(Shortcut.load(Self.shortcutKey, default: Self.defaultShortcut))
        audio.start(speakerLimit: speakerLimit) { [weak self] state in
            DispatchQueue.main.async {
                guard let self, self.session == session else { return }
                self.receive(state)
            }
        }
    }

    func stop() {
        session = nil
        hotKey = nil
        shortcutUnavailable = false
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
        for process in processes {
            let processApp = runningApps.first { $0.processIdentifier == process.pid }
            let owner = processApp?.bundleURL.flatMap { bundle in
                runningApps.filter { candidate in
                    candidate.activationPolicy != .prohibited &&
                        candidate.bundleURL.map { bundle.path.hasPrefix($0.path + "/") } == true
                }.max { ($0.bundleURL?.path.count ?? 0) < ($1.bundleURL?.path.count ?? 0) }
            }
            let app = owner ?? processApp ?? runningApps.first { process.bundleID != nil && $0.bundleIdentifier == process.bundleID }
            let key = app?.bundleIdentifier ?? process.bundleID ?? "pid:\(process.pid)"
            let name = app?.localizedName ?? process.bundleID ?? "Audio process \(process.pid)"
            apps[key] = MixerPlayingApp(id: key, name: name, icon: app?.icon)
        }
        return apps.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func notchView() -> AnyView { AnyView(MixerView(module: self)) }
    func widgetView() -> AnyView? { AnyView(MixerWidget(module: self)) }
    func settingsView() -> AnyView? { AnyView(MixerSettings(module: self)) }

    func quickActions() -> [QuickAction] {
        [
            QuickAction(id: "mixer.micMute", title: "Mic Mute", symbol: "mic.slash.fill",
                        keywords: ["microphone", "input"], isOn: { [weak self] in self?.state.micMuted == true },
                        perform: { [weak self] in self?.toggleMicMute() }),
            QuickAction(id: "mixer.nextOutput", title: "Next Audio Output", symbol: "speaker.wave.2",
                        keywords: ["speaker", "headphones", "sound"], perform: { [weak self] in self?.audio.nextOutput() })
        ]
    }
}

private struct MixerPlayingApp: Identifiable {
    let id: String
    let name: String
    let icon: NSImage?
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
                Text(message).font(.system(size: 10)).foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .task {
            guard #available(macOS 14.2, *) else { return }
            while !Task.isCancelled {
                let result = await module.playingApps()
                guard !Task.isCancelled else { return }
                apps = result
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }

    private var status: String? {
        if let error = module.state.error { return error }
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
                            Button { module.select(device, direction: direction) } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: device.symbol).frame(width: 14)
                                    Text(device.name).lineLimit(1)
                                    Spacer(minLength: 0)
                                    if device.id == selected {
                                        Image(systemName: "checkmark").foregroundStyle(Theme.accent)
                                    }
                                }
                                .font(.system(size: 11))
                                .padding(.horizontal, 4)
                                .frame(minHeight: 25)
                                .background(device.id == selected ? Theme.cardHover : .clear, in: RoundedRectangle(cornerRadius: 5))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(!device.selectable || device.id == selected)
                            .accessibilityAddTraits(device.id == selected ? .isSelected : [])
                            .help(device.name)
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
                                HStack(spacing: 6) {
                                    if let icon = app.icon {
                                        Image(nsImage: icon).resizable().frame(width: 16, height: 16).accessibilityHidden(true)
                                    } else {
                                        Image(systemName: "waveform").frame(width: 16).accessibilityHidden(true)
                                    }
                                    Text(app.name).lineLimit(1).help(app.name)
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
                }
            }
        }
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
                .font(.system(size: 12, weight: .semibold)).lineLimit(2)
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
            }
            Section("Microphone") {
                LabeledContent("Mic Mute shortcut") {
                    ShortcutRecorder(key: MixerModule.shortcutKey, defaultShortcut: MixerModule.defaultShortcut,
                                     onChange: module.registerShortcut)
                }
                if module.shortcutUnavailable {
                    Text("The shortcut couldn’t be registered. Try another combination.").foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }
}
