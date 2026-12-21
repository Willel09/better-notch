import CoreAudio
import Foundation

/// Per-app volume through public Core Audio process taps (macOS 14.2+).
///
/// For each controlled app a private tap (muted only while it is being read) feeds an aggregate
/// device (tap + current output device); an IO callback re-plays the audio scaled by a gain.
/// Nothing is recorded or stored. Every failure path destroys the tap, which restores the app's
/// normal audio, so the worst outcome is "no per-app control", never silence.
final class MixerAppVolume {
    struct Target: Hashable {
        let key: String
        let processes: [UInt32]
    }

    enum Availability: Equatable {
        case available
        case unsupportedSystem
        case missingUsageDescription

        var message: String? {
            switch self {
            case .available: return nil
            case .unsupportedSystem: return "Per-app volume needs macOS 14.2 or later."
            case .missingUsageDescription:
                return "Per-app volume is unavailable: this build has no NSAudioCaptureUsageDescription in its Info.plist."
            }
        }
    }

    /// Checked before any tap is created; without the key macOS can't present the permission prompt.
    static var availability: Availability {
        guard #available(macOS 14.2, *) else { return .unsupportedSystem }
        let text = Bundle.main.object(forInfoDictionaryKey: "NSAudioCaptureUsageDescription") as? String
        return text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? .available : .missingUsageDescription
    }

    private final class Tap {
        let processes: Set<UInt32>
        let outputUID: String
        /// Serial queue the IO callback runs on. `gain` is only touched there.
        let ioQueue: DispatchQueue
        private(set) var gain: Float
        var tapID = AudioObjectID(kAudioObjectUnknown)
        var aggregateID = AudioObjectID(kAudioObjectUnknown)
        var procID: AudioDeviceIOProcID?

        init(processes: Set<UInt32>, outputUID: String, gain: Float) {
            self.processes = processes
            self.outputUID = outputUID
            self.gain = gain
            ioQueue = DispatchQueue(label: "BetterNotch.MixerAppVolume.IO.\(UUID().uuidString)", qos: .userInteractive)
        }

        /// Must run on `ioQueue`.
        func currentGain() -> Float { gain }

        func setGain(_ value: Float) { ioQueue.async { self.gain = value } }
    }

    private let queue = DispatchQueue(label: "BetterNotch.MixerAppVolume", qos: .userInitiated)
    private var taps: [String: Tap] = [:]
    private var failed: [String: Date] = [:]

    /// Brings taps in line with the wanted gains. `gains` only lists apps whose gain is not 1.
    /// `completion` runs on the main queue with a user-facing error, if any.
    func reconcile(gains: [String: Double], targets: [Target], outputUID: String?,
                   completion: @escaping (String?) -> Void) {
        queue.async {
            let availability = Self.availability
            var error = availability.message
            let byKey = Dictionary(targets.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
            for key in Array(self.taps.keys) {
                let wanted = availability == .available && gains[key] != nil && byKey[key] != nil
                if !wanted || self.taps[key]?.outputUID != outputUID ||
                    self.taps[key]?.processes != Set(byKey[key]?.processes ?? []) {
                    self.destroy(key)
                }
            }
            if #available(macOS 14.2, *), availability == .available, let outputUID {
                for (key, gain) in gains {
                    guard let target = byKey[key], !target.processes.isEmpty else { continue }
                    if let tap = self.taps[key] {
                        tap.setGain(Float(gain))
                        continue
                    }
                    // Don't hammer a permission prompt the user just dismissed.
                    if let date = self.failed[key], Date().timeIntervalSince(date) < 30 { continue }
                    if let tap = self.create(target: target, outputUID: outputUID, gain: Float(gain)) {
                        self.taps[key] = tap
                        self.failed[key] = nil
                    } else {
                        self.failed[key] = Date()
                        error = "Couldn’t control this app’s volume; its audio is unchanged. Check System Audio Recording access for Better Notch in System Settings › Privacy & Security."
                    }
                }
            }
            DispatchQueue.main.async { completion(error) }
        }
    }

    func stopAll() {
        queue.async {
            for key in Array(self.taps.keys) { self.destroy(key) }
            self.failed.removeAll()
        }
    }

    private func destroy(_ key: String) {
        guard let tap = taps.removeValue(forKey: key) else { return }
        Self.teardown(tap)
    }

    private static func teardown(_ tap: Tap) {
        if tap.aggregateID != kAudioObjectUnknown {
            if let procID = tap.procID {
                AudioDeviceStop(tap.aggregateID, procID)
                AudioDeviceDestroyIOProcID(tap.aggregateID, procID)
                tap.procID = nil
            }
            AudioHardwareDestroyAggregateDevice(tap.aggregateID)
            tap.aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if #available(macOS 14.2, *), tap.tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tap.tapID)
            tap.tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    private static func isFloat32PCM(_ format: AudioStreamBasicDescription) -> Bool {
        format.mFormatID == kAudioFormatLinearPCM &&
            format.mFormatFlags & kAudioFormatFlagIsFloat != 0 && format.mBitsPerChannel == 32
    }

    private static func format(of id: AudioObjectID, selector: AudioObjectPropertySelector,
                               scope: AudioObjectPropertyScope) -> AudioStreamBasicDescription? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &format) == noErr ? format : nil
    }

    @available(macOS 14.2, *)
    private func create(target: Target, outputUID: String, gain: Float) -> Tap? {
        let tap = Tap(processes: Set(target.processes), outputUID: outputUID, gain: gain)

        let description = CATapDescription(stereoMixdownOfProcesses: target.processes.map { AudioObjectID($0) })
        description.name = "Better Notch app volume"
        description.isPrivate = true
        // Only silences the app while this tap is actually being read.
        description.muteBehavior = .mutedWhenTapped
        guard AudioHardwareCreateProcessTap(description, &tap.tapID) == noErr else { return nil }

        // Only continue for the sample format the render code understands.
        guard let tapFormat = Self.format(of: tap.tapID, selector: kAudioTapPropertyFormat, scope: kAudioObjectPropertyScopeGlobal),
              Self.isFloat32PCM(tapFormat) else {
            Self.teardown(tap)
            return nil
        }

        let properties: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Better Notch app volume",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: description.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true
            ]]
        ]
        guard AudioHardwareCreateAggregateDevice(properties as CFDictionary, &tap.aggregateID) == noErr else {
            Self.teardown(tap)
            return nil
        }
        // The output side must also be Float32 (layout, interleaved or planar, is handled in render).
        guard let outFormat = Self.format(of: tap.aggregateID, selector: kAudioDevicePropertyStreamFormat,
                                          scope: kAudioObjectPropertyScopeOutput),
              Self.isFloat32PCM(outFormat), outFormat.mSampleRate == tapFormat.mSampleRate else {
            Self.teardown(tap)
            return nil
        }

        let status = AudioDeviceCreateIOProcIDWithBlock(&tap.procID, tap.aggregateID, tap.ioQueue) { [tap] _, input, _, output, _ in
            Self.render(input: input, output: output, gain: tap.currentGain())
        }
        guard status == noErr, let procID = tap.procID, AudioDeviceStart(tap.aggregateID, procID) == noErr else {
            Self.teardown(tap)
            return nil
        }
        return tap
    }

    /// One audio channel inside an AudioBufferList: interleaved buffers give stride > 1, planar stride 1.
    private struct Channel {
        let base: UnsafeMutablePointer<Float>
        let stride: Int
        let frames: Int
    }

    private static func channel(_ index: Int, in list: UnsafeMutableAudioBufferListPointer) -> Channel? {
        var offset = index
        for buffer in list {
            let count = Int(buffer.mNumberChannels)
            if offset >= count { offset -= count; continue }
            guard let data = buffer.mData else { return nil }
            let frames = Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * count)
            guard frames > 0 else { return nil }
            let base = data.assumingMemoryBound(to: Float.self)
            return Channel(base: base + offset, stride: count, frames: frames)
        }
        return nil
    }

    /// Copies tap audio into the output buffers, scaled by `gain`. Mono fans out to every output
    /// channel; extra output channels beyond the input's stay silent. Works for interleaved and planar.
    private static func render(input: UnsafePointer<AudioBufferList>, output: UnsafeMutablePointer<AudioBufferList>, gain: Float) {
        // Avoid allocating channel arrays on the real-time audio path.
        let sources = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let mono = sources.count == 1 && sources[0].mNumberChannels == 1
        var index = 0
        for buffer in UnsafeMutableAudioBufferListPointer(output) {
            let count = Int(buffer.mNumberChannels)
            defer { index += count }
            guard count > 0, let data = buffer.mData else { continue }
            memset(data, 0, Int(buffer.mDataByteSize))
            let destination = data.assumingMemoryBound(to: Float.self)
            let frames = Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * count)
            for offset in 0..<count {
                guard let source = channel(mono ? 0 : index + offset, in: sources) else { continue }
                for frame in 0..<min(source.frames, frames) {
                    destination[frame * count + offset] = source.base[frame * source.stride] * gain
                }
            }
        }
    }
}
