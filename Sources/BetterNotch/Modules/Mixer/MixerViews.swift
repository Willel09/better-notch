import SwiftUI
import AppKit

struct MixerPlayingApp: Identifiable {
    let id: String
    let name: String
    let icon: NSImage?
    var running = true
}

private enum MixerPage: String { case output, input, apps }

/// Sound tab: header with page chips, then a quiet list of devices (radio, icon, name, volume) or playing apps.
struct MixerView: View {
    @ObservedObject var module: MixerModule
    @State private var apps: [MixerPlayingApp]?
    @State private var page: MixerPage = .output

    var body: some View {
        VStack(spacing: 6) {
            NotchHeader("Sound") {
                HStack(spacing: 4) {
                    NotchChip("Output", symbol: "speaker.wave.2.fill", selected: page == .output) { page = .output }
                    NotchChip("Input", symbol: "mic.fill", selected: page == .input) { page = .input }
                    NotchChip("Apps", symbol: "app.badge", selected: page == .apps) { page = .apps }
                }
            } trailing: {
                NotchIconButton(symbol: module.state.outputMuted ? "speaker.slash.fill" : "speaker.wave.2.fill", size: 24,
                                help: module.state.outputMuted ? "Unmute Output" : "Mute Output",
                                tint: module.state.outputMuted ? Theme.red : .white) { module.toggleOutputMute() }
                    .disabled(!module.state.canMuteOutput)
                NotchIconButton(symbol: module.state.micMuted ? "mic.slash.fill" : "mic.fill", size: 24,
                                help: module.state.micMuted ? "Unmute Mic" : "Mute Mic",
                                tint: module.state.micMuted ? Theme.red : .white) { module.toggleMicMute() }
            }
            switch page {
            case .output: MixerDeviceList(module: module, direction: .output)
            case .input: MixerDeviceList(module: module, direction: .input)
            case .apps: appsList
            }
            if let message = status {
                Text(message).font(.system(size: 10)).foregroundStyle(Theme.orange).lineLimit(2).notchHelp(message)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .onAppear { reportHeight() }
        .onChange(of: heightKey) { reportHeight() }
        .task(id: page) {
            guard page == .apps, #available(macOS 14.2, *) else { return }
            while !Task.isCancelled {
                let result = await module.playingApps()
                guard !Task.isCancelled else { return }
                apps = result
                do { try await Task.sleep(for: .milliseconds(1500)) } catch { return }
            }
        }
    }

    private var heightKey: [Int] {
        [page == .output ? 0 : page == .input ? 1 : 2, module.state.outputs.count, module.state.inputs.count,
         apps?.count ?? -1, status == nil ? 0 : 1]
    }

    private func reportHeight() {
        let body: CGFloat
        switch page {
        case .output: body = module.state.outputs.isEmpty ? 60 : CGFloat(module.state.outputs.count) * 35
        case .input: body = module.state.inputs.isEmpty ? 60 : CGFloat(module.state.inputs.count) * 35
        case .apps: body = (apps?.isEmpty ?? true) ? 70 : CGFloat(apps?.count ?? 0) * 33
        }
        let h = min(254, max(90, 30 + body + 8 + (status == nil ? 0 : 20)))
        guard abs(h - module.reportedHeight) > 0.5 else { return }
        module.reportedHeight = h
        NotificationCenter.default.post(name: .notchTabContentChanged, object: module.id)
    }

    private var status: String? {
        if let error = module.state.error ?? module.appError { return error }
        guard module.state.micMuteLimited else { return nil }
        return module.state.micMuted ? "Mic mute isn’t available on every input channel." : "Some input levels couldn’t be restored yet."
    }

    @ViewBuilder private var appsList: some View {
        if let apps, !apps.isEmpty {
            ScrollView {
                VStack(spacing: 3) {
                    ForEach(apps) { app in
                        NotchRow {
                            HStack(spacing: 8) {
                                if let icon = app.icon {
                                    Image(nsImage: icon).resizable().frame(width: 18, height: 18).accessibilityHidden(true)
                                } else {
                                    Image(systemName: "waveform").frame(width: 18).foregroundStyle(Theme.secondary).accessibilityHidden(true)
                                }
                                Text(app.name).font(.system(size: 11, weight: .medium)).lineLimit(1).notchHelp(app.name)
                                Spacer(minLength: 8)
                                if module.perAppActive {
                                    Slider(value: Binding(get: { module.appGain(app.id) },
                                                          set: { module.setAppGain($0, for: app) }), in: 0...1)
                                        .controlSize(.mini).tint(.white).frame(width: 150)
                                        .accessibilityLabel("\(app.name) volume")
                                    Text(module.appGain(app.id).bnPercent)
                                        .font(.system(size: 10, weight: .medium).monospacedDigit()).foregroundStyle(Theme.secondary)
                                        .frame(width: 34, alignment: .trailing)
                                }
                            }
                            .frame(minHeight: 22)
                        }
                    }
                }
            }
        } else {
            VStack(spacing: 3) {
                Image(systemName: "waveform").font(.system(size: 18)).foregroundStyle(Theme.tertiary)
                Text(apps == nil ? "Loading audio activity…" : "No active audio streams")
                    .font(.system(size: 11)).foregroundStyle(Theme.secondary)
                if apps != nil, module.perAppAvailability == .available, !module.perAppVolume {
                    Text("Turn on per-app volume in Settings to get a slider per app.")
                        .font(.system(size: 10)).foregroundStyle(Theme.tertiary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// Radio-style device list. Also used by the Media tab's audio output popover.
struct MixerDeviceList: View {
    @ObservedObject var module: MixerModule
    let direction: MixerDirection
    var compact = false

    var body: some View {
        let isOutput = direction == .output
        let devices = isOutput ? module.state.outputs : module.state.inputs
        let selected = isOutput ? module.state.outputID : module.state.inputID
        let volume = isOutput ? module.state.outputVolume : module.state.inputVolume
        let muted = isOutput ? module.state.outputMuted : module.state.micMuted
        ScrollView {
            VStack(spacing: 3) {
                ForEach(devices) { device in
                    let isSelected = device.id == selected
                    NotchRow(selected: isSelected) {
                        HStack(spacing: 8) {
                            Button { module.select(device, direction: direction) } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 13))
                                        .foregroundStyle(isSelected ? Color.white : Theme.tertiary)
                                    if !compact {
                                        Image(systemName: device.symbol).font(.system(size: 11)).frame(width: 16)
                                            .foregroundStyle(Theme.secondary)
                                    }
                                    Text(device.name).font(.system(size: 11, weight: isSelected ? .semibold : .medium)).lineLimit(1)
                                    Spacer(minLength: 0)
                                }
                                .foregroundStyle(device.selectable ? Color.white : Theme.tertiary)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(!device.selectable || isSelected)
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                            .notchHelp(device.selectable ? device.name : "\(device.name) can’t be used as the default device")
                            if isSelected {
                                if let volume {
                                    Slider(value: Binding(get: {
                                        (isOutput ? module.state.outputVolume : module.state.inputVolume) ?? volume
                                    }, set: {
                                        module.setVolume($0, direction: direction, deviceID: selected)
                                    }), in: 0...1)
                                    .controlSize(.mini).tint(.white).frame(width: compact ? 80 : 160).disabled(muted)
                                    .accessibilityLabel("\(isOutput ? "Output" : "Input") volume")
                                    Text(muted ? "Muted" : volume.bnPercent)
                                        .font(.system(size: 10, weight: .medium).monospacedDigit()).foregroundStyle(Theme.secondary)
                                        .frame(width: 36, alignment: .trailing)
                                } else {
                                    Text("No volume control").font(.system(size: 10)).foregroundStyle(Theme.tertiary)
                                }
                            }
                        }
                        .frame(minHeight: 22)
                    }
                }
                if devices.isEmpty {
                    Text("No \(isOutput ? "output" : "input") devices").font(.system(size: 11)).foregroundStyle(Theme.secondary)
                        .frame(maxWidth: .infinity, minHeight: 60)
                }
            }
        }
    }
}
