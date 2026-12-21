import CoreAudio
import Foundation

enum MixerDirection {
    case output, input

    var scope: AudioObjectPropertyScope {
        self == .output ? kAudioDevicePropertyScopeOutput : kAudioDevicePropertyScopeInput
    }

    var defaultAddress: AudioObjectPropertyAddress {
        MixerHAL.address(self == .output ? kAudioHardwarePropertyDefaultOutputDevice : kAudioHardwarePropertyDefaultInputDevice)
    }
}

struct MixerDevice: Identifiable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let transport: UInt32
    let selectable: Bool
    let headphones: Bool
    fileprivate let volume: [MixerControl]
    fileprivate let mute: [MixerControl]
    fileprivate let channels: UInt32

    var symbol: String {
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn: return headphones ? "headphones" : "laptopcomputer"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "antenna.radiowaves.left.and.right"
        case kAudioDeviceTransportTypeUSB: return "cable.connector"
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: return "display"
        case kAudioDeviceTransportTypeAirPlay: return "airplay.audio"
        default: return headphones ? "headphones" : "waveform"
        }
    }

    fileprivate var wirelessOrHeadphones: Bool {
        headphones || transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    fileprivate var builtInSpeakers: Bool { transport == kAudioDeviceTransportTypeBuiltIn && !headphones }

    fileprivate var hasMuteCoverage: Bool {
        let controls = volume + mute
        return controls.contains { $0.element == kAudioObjectPropertyElementMain } ||
            Set(controls.map(\.element)).count == channels
    }

    fileprivate var level: Double? {
        let values = volume.compactMap { $0.read(from: id) }
        guard !values.isEmpty else { return nil }
        return values.reduce(0, +) / Double(values.count)
    }
}

struct MixerAudioState {
    var outputs: [MixerDevice] = []
    var inputs: [MixerDevice] = []
    var outputID: AudioDeviceID = kAudioObjectUnknown
    var inputID: AudioDeviceID = kAudioObjectUnknown
    var outputVolume: Double?
    var inputVolume: Double?
    var outputMuted = false
    var canMuteOutput = false
    var micMuted = false
    var micMuteLimited = false
    var error: String?

    var output: MixerDevice? { outputs.first { $0.id == outputID } }
}

struct MixerAudioProcess {
    let objectID: UInt32
    let pid: pid_t
    let bundleID: String?
    let running: Bool
}

/// Opt-in behaviour; every field defaults to "off".
struct MixerAudioConfig: Equatable {
    var speakerLimit: Double?
    var headphoneLimit: Double?
    var enforceHeadphoneLimit = false
    var preferredInputUID: String?
    var preferredOutputUID: String?
}

private struct MixerControl: Hashable {
    let selector: AudioObjectPropertySelector
    let scope: AudioObjectPropertyScope
    let element: AudioObjectPropertyElement

    var address: AudioObjectPropertyAddress { MixerHAL.address(selector, scope: scope, element: element) }
    var isMute: Bool { selector == kAudioDevicePropertyMute }
    var silenced: Double { isMute ? 1 : 0 }

    func read(from id: AudioDeviceID) -> Double? {
        if isMute { return MixerHAL.read(id, address, UInt32(0)).map(Double.init) }
        return MixerHAL.read(id, address, Float32(0)).map(Double.init)
    }

    @discardableResult
    func write(_ value: Double, to id: AudioDeviceID) -> Bool {
        if isMute { return MixerHAL.write(id, address, value == 0 ? UInt32(0) : UInt32(1)) }
        return MixerHAL.write(id, address, Float32(min(1, max(0, value))))
    }
}

private enum MixerHAL {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func address(_ selector: AudioObjectPropertySelector,
                        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    static func read<T>(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress, _ initial: T) -> T? {
        var address = address
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutableBytes(of: &value) { bytes in
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, bytes.baseAddress!)
        }
        return status == noErr && size == MemoryLayout<T>.size ? value : nil
    }

    static func write<T>(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress, _ value: T) -> Bool {
        var address = address
        return withUnsafeBytes(of: value) { bytes in
            AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(bytes.count), bytes.baseAddress!) == noErr
        }
    }

    static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        guard let result = read(id, address(selector), Optional<Unmanaged<CFString>>.none),
              let result else { return nil }
        return result.takeRetainedValue() as String
    }

    static func ids(_ id: AudioObjectID, _ property: AudioObjectPropertyAddress) -> [UInt32]? {
        var address = property
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr else { return nil }
        guard size > 0 else { return [] }
        let stride = MemoryLayout<UInt32>.stride
        guard Int(size).isMultiple(of: stride) else { return nil }
        var values = [UInt32](repeating: 0, count: Int(size) / stride)
        let status = values.withUnsafeMutableBytes { bytes in
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, bytes.baseAddress!)
        }
        return status == noErr ? Array(values.prefix(Int(size) / stride)) : nil
    }

    static func channelCount(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope) -> UInt32 {
        var address = address(kAudioDevicePropertyStreamConfiguration, scope: scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr,
              size >= MemoryLayout<AudioBufferList>.size else { return 0 }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { buffer.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, buffer) == noErr else { return 0 }
        return UnsafeMutableAudioBufferListPointer(buffer.assumingMemoryBound(to: AudioBufferList.self))
            .reduce(0) { $0 + $1.mNumberChannels }
    }

    static func controls(_ selector: AudioObjectPropertySelector, id: AudioDeviceID,
                         scope: AudioObjectPropertyScope, channels: UInt32) -> [MixerControl] {
        let supported = (0...channels).compactMap { element -> MixerControl? in
            let control = MixerControl(selector: selector, scope: scope, element: element)
            var address = control.address
            var settable: DarwinBoolean = false
            guard AudioObjectHasProperty(id, &address),
                  AudioObjectIsPropertySettable(id, &address, &settable) == noErr,
                  settable.boolValue else { return nil }
            return control
        }
        if let master = supported.first, master.element == kAudioObjectPropertyElementMain { return [master] }
        return supported
    }

    static func isHeadphoneOutput(_ id: AudioDeviceID) -> Bool {
        let scope = kAudioDevicePropertyScopeOutput
        let sources = ids(id, address(kAudioDevicePropertyDataSource, scope: scope)) ?? []
        if let source = sources.first {
            switch source {
            case 0x6864706E: return true  // 'hdpn' (headphones)
            case 0x6973706B: return false // 'ispk' (internal speakers)
            default: break
            }
        }
        let streams = ids(id, address(kAudioDevicePropertyStreams, scope: scope)) ?? []
        return streams.contains { stream in
            (read(stream, address(kAudioStreamPropertyIsActive), UInt32(1)) ?? 1) != 0 &&
                read(stream, address(kAudioStreamPropertyTerminalType), UInt32(0)) == kAudioStreamTerminalTypeHeadphones
        }
    }

    static func devices(_ ids: [AudioDeviceID], direction: MixerDirection) -> [MixerDevice] {
        let scope = direction.scope
        return ids.compactMap { id -> MixerDevice? in
            let channels = channelCount(id, scope)
            guard channels > 0, let uid = string(id, kAudioDevicePropertyDeviceUID) else { return nil }
            let canDefault = read(id, address(kAudioDevicePropertyDeviceCanBeDefaultDevice, scope: scope), UInt32(1)) ?? 1
            return MixerDevice(
                id: id, uid: uid, name: string(id, kAudioObjectPropertyName) ?? "Audio device",
                transport: read(id, address(kAudioDevicePropertyTransportType), UInt32(0)) ?? 0,
                selectable: canDefault != 0,
                headphones: direction == .output && isHeadphoneOutput(id),
                volume: controls(kAudioDevicePropertyVolumeScalar, id: id, scope: scope, channels: channels),
                mute: controls(kAudioDevicePropertyMute, id: id, scope: scope, channels: channels),
                channels: channels
            )
        }
        .sorted { lhs, rhs in
            let order = lhs.name.localizedStandardCompare(rhs.name)
            return order == .orderedSame ? lhs.uid < rhs.uid : order == .orderedAscending
        }
    }
}

/// All HAL calls and saved control values stay on a serial queue.
final class MixerAudio {
    private struct Listener: Hashable {
        let id: AudioObjectID
        let selector: AudioObjectPropertySelector
        var scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
        var element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain

        var address: AudioObjectPropertyAddress { MixerHAL.address(selector, scope: scope, element: element) }
    }

    private let queue = DispatchQueue(label: "BetterNotch.MixerAudio", qos: .userInitiated)
    private var publish: ((MixerAudioState) -> Void)?
    private var listeners: [Listener: AudioObjectPropertyListenerBlock] = [:]
    private var state = MixerAudioState()
    private var micBackup: [String: [MixerControl: Double]] = [:]
    private var outputBackup: [String: [MixerControl: Double]] = [:]
    private var config = MixerAudioConfig()
    private var lastOutput: MixerDevice?

    func start(config: MixerAudioConfig, publish: @escaping (MixerAudioState) -> Void) {
        queue.async {
            self.config = config
            self.publish = publish
            self.refreshDevices()
        }
    }

    func stop() {
        queue.async {
            self.publish = nil
            for listener in Array(self.listeners.keys) { self.remove(listener) }
            let ids = MixerHAL.ids(MixerHAL.system, MixerHAL.address(kAudioHardwarePropertyDevices)) ?? []
            if !self.micBackup.isEmpty {
                self.micBackup = self.restore(self.micBackup, on: MixerHAL.devices(ids, direction: .input))
            }
            if !self.outputBackup.isEmpty {
                self.outputBackup = self.restore(self.outputBackup, on: MixerHAL.devices(ids, direction: .output))
            }
            self.state = MixerAudioState()
            self.lastOutput = nil
        }
    }

    func setConfig(_ config: MixerAudioConfig) {
        queue.async {
            guard self.config != config else { return }
            self.config = config
            guard self.publish != nil else { return }
            // Apply preference changes right away (headphone cap, preferred devices).
            self.enforcePreferred(.input)
            self.enforcePreferred(.output)
            self.enforceHeadphoneCap(connected: true)
            self.publishControls()
        }
    }

    /// Hardware-key style step of the default output volume.
    func adjustOutputVolume(by delta: Double) {
        update { audio in
            guard let device = audio.state.output, audio.isCurrent(device, direction: .output),
                  audio.outputBackup[device.uid] == nil else { return }
            guard let level = device.level else {
                audio.state.error = "This output has no software volume control."
                return
            }
            var target = min(1, max(0, level + delta))
            if device.wirelessOrHeadphones, let limit = audio.config.headphoneLimit, audio.config.enforceHeadphoneLimit {
                target = min(target, limit)
            }
            if !device.mute.isEmpty, delta > 0, audio.isMuted(device) {
                _ = device.mute.map { $0.write(0, to: device.id) }
            }
            if !audio.writeVolume(target, device: device) { audio.state.error = "Couldn’t change volume." }
        }
    }

    /// Switches to the preferred device when one is configured and available.
    private func enforcePreferred(_ direction: MixerDirection) {
        let uid = direction == .input ? config.preferredInputUID : config.preferredOutputUID
        guard let uid else { return }
        let devices = direction == .input ? state.inputs : state.outputs
        let current = direction == .input ? state.inputID : state.outputID
        guard let target = devices.first(where: { $0.uid == uid }), target.selectable, target.id != current,
              MixerHAL.write(MixerHAL.system, direction.defaultAddress, target.id) else { return }
        if direction == .input { state.inputID = target.id } else { state.outputID = target.id }
    }

    /// Caps volume on headphones/Bluetooth. `connected` also covers plug-in / start-up moments.
    private func enforceHeadphoneCap(connected: Bool) {
        guard let limit = config.headphoneLimit, let output = state.output, output.wirelessOrHeadphones,
              outputBackup[output.uid] == nil, isCurrent(output, direction: .output),
              connected || config.enforceHeadphoneLimit else { return }
        for control in output.volume where (control.read(from: output.id) ?? 0) > limit + 0.001 {
            if !control.write(limit, to: output.id) { state.error = "Couldn’t limit headphone volume." }
        }
    }

    func select(_ device: MixerDevice, direction: MixerDirection) {
        queue.async {
            guard self.publish != nil else { return }
            self.switchDefault(to: device, direction: direction)
        }
    }

    func nextOutput() {
        queue.async {
            guard self.publish != nil else { return }
            let outputs = self.state.outputs.filter(\.selectable)
            guard !outputs.isEmpty else { return }
            let current = outputs.firstIndex { $0.id == self.state.outputID } ?? (outputs.count - 1)
            self.switchDefault(to: outputs[(current + 1) % outputs.count], direction: .output)
        }
    }

    private func switchDefault(to device: MixerDevice, direction: MixerDirection) {
        guard MixerHAL.string(device.id, kAudioDevicePropertyDeviceUID) == device.uid,
              MixerHAL.write(MixerHAL.system, direction.defaultAddress, device.id) else {
            state.error = "Couldn’t switch audio devices."
            publishControls()
            return
        }
        state.error = nil
        refreshDevices()
    }

    func setVolume(_ value: Double, direction: MixerDirection, deviceID: AudioDeviceID) {
        update { audio in
            let device = direction == .output ? audio.state.output : audio.state.inputs.first { $0.id == audio.state.inputID }
            guard let device, device.id == deviceID, audio.isCurrent(device, direction: direction),
                  direction == .output ? audio.outputBackup[device.uid] == nil : !audio.state.micMuted else { return }
            var value = min(1, max(0, value))
            // Respect the headphone cap before the level is written, not only afterwards.
            if direction == .output, device.wirelessOrHeadphones, let limit = audio.config.headphoneLimit,
               audio.config.enforceHeadphoneLimit {
                value = min(value, limit)
            }
            if !audio.writeVolume(value, device: device) { audio.state.error = "Couldn’t change volume." }
        }
    }

    func toggleOutputMute() {
        update { audio in
            guard let device = audio.state.output, audio.isCurrent(device, direction: .output) else { return }
            if let backup = audio.outputBackup[device.uid] {
                audio.outputBackup[device.uid] = audio.restore([device.uid: backup], on: [device])[device.uid]
                if audio.outputBackup[device.uid] != nil { audio.state.error = "Couldn’t restore output volume." }
            } else if !device.mute.isEmpty {
                let target: Double = audio.isMuted(device) ? 0 : 1
                let results = device.mute.map { $0.write(target, to: device.id) }
                if results.contains(false) { audio.state.error = "Couldn’t change output mute." }
            } else if !device.volume.isEmpty {
                var backup: [MixerControl: Double] = [:]
                if !audio.silence(device.volume, on: device, saving: &backup) {
                    audio.state.error = "Couldn’t mute all output channels."
                }
                if !backup.isEmpty { audio.outputBackup[device.uid] = backup }
            }
        }
    }

    func toggleMicMute() {
        update { audio in
            audio.state.micMuted.toggle()
            audio.applyMicMute()
            audio.refreshListeners()
        }
    }

    func activeProcesses(_ completion: @escaping ([MixerAudioProcess]?) -> Void) {
        queue.async {
            let processes: [MixerAudioProcess]?
            if #available(macOS 14.2, *), self.publish != nil {
                processes = MixerHAL.ids(MixerHAL.system, MixerHAL.address(kAudioHardwarePropertyProcessObjectList))?.compactMap { id in
                    guard let pid = MixerHAL.read(id, MixerHAL.address(kAudioProcessPropertyPID), pid_t(0)),
                          pid > 0 else { return nil }
                    let running = MixerHAL.read(id, MixerHAL.address(kAudioProcessPropertyIsRunningOutput), UInt32(0)) == 1
                    return MixerAudioProcess(objectID: id, pid: pid, bundleID: MixerHAL.string(id, kAudioProcessPropertyBundleID),
                                             running: running)
                }
            } else {
                processes = nil
            }
            DispatchQueue.main.async { completion(processes) }
        }
    }

    private func update(_ change: @escaping (MixerAudio) -> Void) {
        queue.async {
            guard self.publish != nil else { return }
            self.state.error = nil
            change(self)
            self.publishControls()
        }
    }

    private func isCurrent(_ device: MixerDevice, direction: MixerDirection) -> Bool {
        MixerHAL.read(MixerHAL.system, direction.defaultAddress, kAudioObjectUnknown) == device.id &&
            MixerHAL.string(device.id, kAudioDevicePropertyDeviceUID) == device.uid
    }

    private func isMuted(_ device: MixerDevice) -> Bool {
        if outputBackup[device.uid] != nil { return device.level == 0 }
        return !device.mute.isEmpty && device.mute.allSatisfy { $0.read(from: device.id) == 1 }
    }

    private func writeVolume(_ value: Double, device: MixerDevice) -> Bool {
        let results = device.volume.map { $0.write(value, to: device.id) }
        return !results.isEmpty && !results.contains(false)
    }

    private func refreshDevices(deviceListChanged: Bool = false) {
        guard let ids = MixerHAL.ids(MixerHAL.system, MixerHAL.address(kAudioHardwarePropertyDevices)) else {
            refreshListeners()
            return
        }
        state.outputs = MixerHAL.devices(ids, direction: .output)
        state.inputs = MixerHAL.devices(ids, direction: .input)
        state.outputID = MixerHAL.read(MixerHAL.system, MixerDirection.output.defaultAddress, kAudioObjectUnknown) ?? kAudioObjectUnknown
        state.inputID = MixerHAL.read(MixerHAL.system, MixerDirection.input.defaultAddress, kAudioObjectUnknown) ?? kAudioObjectUnknown

        if deviceListChanged {
            enforcePreferred(.input)
            enforcePreferred(.output)
            // Bluetooth devices often grab the default a moment after they appear.
            queue.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, self.publish != nil else { return }
                self.enforcePreferred(.input)
                self.enforcePreferred(.output)
                self.publishControls()
            }
        }

        if let output = state.output {
            if let limit = config.speakerLimit, lastOutput?.wirelessOrHeadphones == true,
               output.builtInSpeakers, isCurrent(output, direction: .output) {
                for control in output.volume where (control.read(from: output.id) ?? 0) > limit {
                    if !control.write(limit, to: output.id) { state.error = "Couldn’t lower speaker volume." }
                }
            }
            let alreadyProtected = lastOutput?.id == output.id && lastOutput?.wirelessOrHeadphones == true
            enforceHeadphoneCap(connected: !alreadyProtected)
            lastOutput = output
        }
        applyMicMute()
        refreshListeners()
        publishControls()
    }

    private func publishControls() {
        let output = state.output
        state.outputVolume = output?.level
        state.inputVolume = state.inputs.first { $0.id == state.inputID }?.level
        state.outputMuted = output.map(isMuted) ?? false
        state.canMuteOutput = output.map { !$0.mute.isEmpty || state.outputVolume != nil } ?? false
        publish?(state)
    }

    private func applyMicMute() {
        guard state.micMuted else {
            micBackup = restore(micBackup, on: state.inputs)
            state.micMuteLimited = !micBackup.isEmpty
            return
        }
        state.micMuteLimited = state.inputs.isEmpty
        for device in state.inputs {
            let controls = device.mute + device.volume
            var backup = micBackup[device.uid] ?? [:]
            let silenced = silence(controls, on: device, saving: &backup)
            if !silenced || !device.hasMuteCoverage {
                state.micMuteLimited = true
            }
            if !backup.isEmpty { micBackup[device.uid] = backup }
        }
    }

    private func silence(_ controls: [MixerControl], on device: MixerDevice,
                         saving backup: inout [MixerControl: Double]) -> Bool {
        // Some devices link mute and gain; read both before writing either.
        let originals = controls.compactMap { control in control.read(from: device.id).map { (control, $0) } }
        var success = originals.count == controls.count
        for (control, original) in originals {
            if control.read(from: device.id) == control.silenced || control.write(control.silenced, to: device.id) {
                if backup[control] == nil { backup[control] = original }
            } else {
                success = false
            }
        }
        return success
    }

    private func restore(_ saved: [String: [MixerControl: Double]], on devices: [MixerDevice]) -> [String: [MixerControl: Double]] {
        var pending = saved
        for device in devices {
            guard let values = pending[device.uid] else { continue }
            // Bring the level back before removing any hardware mute.
            var remaining: [MixerControl: Double] = [:]
            for (control, value) in values.sorted(by: { !$0.key.isMute && $1.key.isMute }) {
                guard let current = control.read(from: device.id) else {
                    remaining[control] = value
                    continue
                }
                if current == control.silenced && current != value && !control.write(value, to: device.id) {
                    remaining[control] = value
                }
            }
            pending[device.uid] = remaining.isEmpty ? nil : remaining
        }
        return pending
    }

    private func refreshListeners() {
        let systemSelectors = [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultInputDevice]
        var wanted = Set(systemSelectors.map { Listener(id: MixerHAL.system, selector: $0) })
        let controls = state.inputs.filter { state.micMuted || $0.id == state.inputID } + [state.output].compactMap { $0 }
        for device in controls {
            for control in device.volume + device.mute {
                wanted.insert(Listener(id: device.id, selector: control.selector, scope: control.scope, element: control.element))
            }
        }
        if let output = state.output {
            wanted.insert(Listener(id: output.id, selector: kAudioDevicePropertyDataSource, scope: kAudioDevicePropertyScopeOutput))
        }
        for listener in Array(listeners.keys) where !wanted.contains(listener) { remove(listener) }
        for listener in wanted where listeners[listener] == nil {
            var address = listener.address
            guard AudioObjectHasProperty(listener.id, &address) else { continue }
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self, self.publish != nil, self.listeners[listener] != nil else { return }
                if listener.id == MixerHAL.system || listener.selector == kAudioDevicePropertyDataSource {
                    self.refreshDevices(deviceListChanged: listener.selector == kAudioHardwarePropertyDevices)
                } else {
                    if listener.scope == kAudioDevicePropertyScopeInput && self.state.micMuted { self.applyMicMute() }
                    if listener.scope == kAudioDevicePropertyScopeOutput { self.enforceHeadphoneCap(connected: false) }
                    self.publishControls()
                }
            }
            if AudioObjectAddPropertyListenerBlock(listener.id, &address, queue, block) == noErr {
                listeners[listener] = block
            }
        }
    }

    private func remove(_ listener: Listener) {
        guard let block = listeners.removeValue(forKey: listener) else { return }
        var address = listener.address
        AudioObjectRemovePropertyListenerBlock(listener.id, &address, queue, block)
    }
}
