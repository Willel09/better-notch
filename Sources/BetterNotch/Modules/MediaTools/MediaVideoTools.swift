import AVFoundation
import AVKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

enum MediaVideoPreset: String, CaseIterable, Identifiable {
    case original = "Original quality (re-encode)"
    case hd1080 = "1080p"
    case hd720 = "720p"
    case sd480 = "480p (smallest)"
    case hevc1080 = "1080p HEVC (small, modern)"
    var id: String { rawValue }
    var avPreset: String {
        switch self {
        case .original: AVAssetExportPresetHighestQuality
        case .hd1080: AVAssetExportPreset1920x1080
        case .hd720: AVAssetExportPreset1280x720
        case .sd480: AVAssetExportPreset640x480
        case .hevc1080: AVAssetExportPresetHEVC1920x1080
        }
    }
}

@MainActor
final class MediaVideoModel: ObservableObject {
    static let shared = MediaVideoModel()

    @Published private(set) var url: URL?
    @Published private(set) var duration = 0.0
    @Published var start = 0.0
    @Published var end = 0.0
    @Published var preset = MediaVideoPreset.hd720
    @Published var muteAudio = false
    @Published var gifFPS = 12
    @Published var gifWidth = 640
    @Published var busy = false
    @Published var progress = 0.0
    @Published var status = "Choose or drop a video."
    @Published var lastOutput: URL?
    @Published private(set) var hasAudio = false
    private(set) var player: AVPlayer?
    private var exportTask: Task<Void, Never>?
    private var activeSession: AVAssetExportSession?

    var trimmed: Bool { start > 0.05 || end < duration - 0.05 }
    var clipLength: Double { max(0, end - start) }

    func choose() {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie]
        if p.runModal() == .OK, let u = p.url { load(u) }
    }

    func load(_ u: URL) {
        guard !busy else { status = "Wait for the current export to finish, or cancel it."; return }
        lastOutput = nil
        url = u
        status = "Loading…"
        player?.pause()
        let asset = AVURLAsset(url: u)
        player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        Task {
            do {
                let d = try await asset.load(.duration).seconds
                let audio = try await asset.loadTracks(withMediaType: .audio)
                hasAudio = !audio.isEmpty
                duration = d.isFinite ? d : 0
                start = 0; end = duration
                status = "\(u.lastPathComponent) · \(MediaVideoModel.clock(duration))"
            } catch {
                status = "Could not read video: \(error.localizedDescription)"
                url = nil
            }
        }
    }

    func seek(to t: Double) {
        player?.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func setStartToPlayhead() { if let t = player?.currentTime().seconds, t.isFinite { start = min(max(0, t), end - 0.1) } }
    func setEndToPlayhead() { if let t = player?.currentTime().seconds, t.isFinite { end = max(min(duration, t), start + 0.1) } }

    static func clock(_ t: Double) -> String {
        let s = Int(t.rounded(.down)), f = Int((t - Double(s)) * 10)
        return String(format: "%d:%02d.%d", s / 60, s % 60, f)
    }

    private var range: CMTimeRange {
        CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600), end: CMTime(seconds: end, preferredTimescale: 600))
    }

    private func outputURL(suffix: String, ext: String) -> URL {
        guard let url else { return CaptureStore.newURL(prefix: "Video", ext: ext, in: CaptureStore.recordingFolder) }
        let name = url.deletingPathExtension().lastPathComponent + suffix
        return CaptureStore.unique(url.deletingLastPathComponent().appendingPathComponent(name).appendingPathExtension(ext))
    }

    // MARK: Operations

    /// Lossless cut (no re-encode) when possible.
    func trim() { export(presetName: AVAssetExportPresetPassthrough, suffix: " trimmed", mute: muteAudio, label: "Trimmed") }

    func compress() {
        let ext = preset == .hevc1080 ? "mp4" : "mp4"
        export(presetName: preset.avPreset, suffix: " compressed", mute: muteAudio, label: "Compressed", ext: ext, type: .mp4)
    }

    func extractAudio() {
        export(presetName: AVAssetExportPresetAppleM4A, suffix: " audio", mute: false, label: "Audio extracted", ext: "m4a", type: .m4a)
    }

    /// Cancels any running export or GIF render and stops playback. Safe to call repeatedly.
    func shutdown() {
        exportTask?.cancel()
        exportTask = nil
        activeSession?.cancelExport()
        activeSession = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        url = nil
        busy = false
        progress = 0
        status = "Choose or drop a video."
    }

    func cancelExport() {
        exportTask?.cancel()
        activeSession?.cancelExport()
    }

    /// Moves a finished temp file next to the source without ever overwriting an existing file.
    nonisolated static func moveWithoutOverwriting(_ temp: URL, to desired: URL) throws -> URL {
        var target = CaptureStore.unique(desired)
        for _ in 0..<20 {
            try Task.checkCancellation()
            do {
                try FileManager.default.moveItem(at: temp, to: target) // fails if target exists
                return target
            } catch let e as CocoaError where e.code == .fileWriteFileExists {
                target = CaptureStore.unique(desired)
            }
        }
        throw NSError(domain: "MediaTools", code: 7, userInfo: [NSLocalizedDescriptionKey: "Could not find a free file name."])
    }

    nonisolated static func makeWorkDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BetterNotch-media-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return dir
    }

    private func export(presetName: String, suffix: String, mute: Bool, label: String, ext: String? = nil, type: AVFileType? = nil) {
        guard let url, !busy else { return }
        busy = true; progress = 0; status = "Exporting…"
        let source = AVURLAsset(url: url)
        let fileExt = ext ?? (url.pathExtension.lowercased() == "mp4" ? "mp4" : "mov")
        let fileType = type ?? (fileExt == "mp4" ? .mp4 : .mov)
        let desired = outputURL(suffix: suffix, ext: fileExt)
        let timeRange = range
        let wantsRange = trimmed
        exportTask = Task {
            let work: URL
            do { work = try Self.makeWorkDir() } catch { busy = false; status = "Failed: \(error.localizedDescription)"; return }
            defer { try? FileManager.default.removeItem(at: work) } // only ever our own temp dir
            do {
                var asset: AVAsset = source
                var exportRange: CMTimeRange? = wantsRange ? timeRange : nil
                if mute {
                    let comp = AVMutableComposition()
                    let tracks = try await source.loadTracks(withMediaType: .video)
                    guard let vt = tracks.first, let ct = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                        throw NSError(domain: "MediaTools", code: 1, userInfo: [NSLocalizedDescriptionKey: "No video track."])
                    }
                    let fullDuration = try await source.load(.duration)
                    let r = exportRange ?? CMTimeRange(start: .zero, duration: fullDuration)
                    try ct.insertTimeRange(r, of: vt, at: .zero)
                    ct.preferredTransform = try await vt.load(.preferredTransform)
                    asset = comp
                    exportRange = nil
                }
                try Task.checkCancellation()
                guard let session = AVAssetExportSession(asset: asset, presetName: presetName) else {
                    throw NSError(domain: "MediaTools", code: 2, userInfo: [NSLocalizedDescriptionKey: "This preset is not available for the video."])
                }
                let temp = work.appendingPathComponent("export").appendingPathExtension(fileExt)
                session.outputURL = temp
                session.outputFileType = session.supportedFileTypes.contains(fileType) ? fileType : session.supportedFileTypes.first
                if let exportRange { session.timeRange = exportRange }
                session.shouldOptimizeForNetworkUse = true
                activeSession = session
                let poll = Task { @MainActor in
                    while !Task.isCancelled { self.progress = Double(session.progress); try? await Task.sleep(for: .milliseconds(250)) }
                }
                await withTaskCancellationHandler {
                    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in session.exportAsynchronously { c.resume() } }
                } onCancel: { session.cancelExport() }
                poll.cancel()
                activeSession = nil
                try Task.checkCancellation()
                guard session.status == .completed else {
                    throw session.error ?? NSError(domain: "MediaTools", code: 3, userInfo: [NSLocalizedDescriptionKey: "Export failed."])
                }
                let final = try Self.moveWithoutOverwriting(temp, to: desired)
                finish(final, label: label)
            } catch is CancellationError {
                busy = false; activeSession = nil; status = "Export canceled."
            } catch {
                busy = false; activeSession = nil
                status = "Failed: \(error.localizedDescription)"
            }
            exportTask = nil
        }
    }

    /// Streams frames one at a time (bounded memory) and refuses jobs that would not fit the memory budget.
    func exportGIF() {
        guard let url, !busy, clipLength > 0.1 else { return }
        busy = true; progress = 0; status = "Rendering GIF…"
        let desired = outputURL(suffix: "", ext: "gif")
        let fps = gifFPS, width = gifWidth
        let from = start, length = min(clipLength, 60)
        exportTask = Task {
            let work: URL
            do { work = try Self.makeWorkDir() } catch { busy = false; status = "Failed: \(error.localizedDescription)"; return }
            defer { try? FileManager.default.removeItem(at: work) }
            do {
                let temp = work.appendingPathComponent("clip.gif")
                try await Self.renderGIF(source: url, to: temp, from: from, length: length, fps: fps, width: width) { p in
                    await MainActor.run { MediaVideoModel.shared.progress = p }
                }
                try Task.checkCancellation()
                let final = try Self.moveWithoutOverwriting(temp, to: desired)
                finish(final, label: "GIF saved")
            } catch is CancellationError {
                busy = false; status = "GIF export canceled."
            } catch {
                busy = false
                status = "Failed: \(error.localizedDescription)"
            }
            exportTask = nil
        }
    }

    /// Frames are produced sequentially off the main actor. ImageIO keeps encoded frame data until finalize,
    /// so the estimated total is capped to keep memory bounded.
    nonisolated private static func renderGIF(source: URL, to out: URL, from: Double, length: Double, fps: Int, width: Int,
                                              progress: @escaping @Sendable (Double) async -> Void) async throws {
        let asset = AVURLAsset(url: source)
        let count = max(1, Int(length * Double(fps)))
        var aspect = 9.0 / 16.0
        if let track = try await asset.loadTracks(withMediaType: .video).first {
            let size = try await track.load(.naturalSize).applying(try await track.load(.preferredTransform))
            if abs(size.width) > 1 { aspect = abs(size.height) / abs(size.width) }
        }
        let frameBytes = Double(width) * Double(width) * max(0.01, aspect) * 4
        let budget = 192.0 * 1024 * 1024
        guard count <= 600, Double(count) * frameBytes <= budget else {
            let maxFrames = max(1, Int(min(600, budget / frameBytes)))
            throw NSError(domain: "MediaTools", code: 8, userInfo: [NSLocalizedDescriptionKey:
                "Too large for a GIF (\(count) frames). Keep it under \(maxFrames) frames: shorten the selection or lower the frame rate or width."])
        }
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: CGFloat(width), height: 10_000)
        let tol = CMTime(seconds: 0.5 / Double(fps), preferredTimescale: 600)
        gen.requestedTimeToleranceBefore = tol
        gen.requestedTimeToleranceAfter = tol
        guard let dest = CGImageDestinationCreateWithURL(out as CFURL, UTType.gif.identifier as CFString, count, nil) else {
            throw NSError(domain: "MediaTools", code: 4, userInfo: [NSLocalizedDescriptionKey: "Could not create GIF."])
        }
        CGImageDestinationSetProperties(dest, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        let frameProps = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 1.0 / Double(fps)]] as CFDictionary
        var added = 0
        for i in 0..<count {
            try Task.checkCancellation()
            let t = CMTime(seconds: from + Double(i) / Double(fps), preferredTimescale: 600)
            let image = try await gen.image(at: t).image
            CGImageDestinationAddImage(dest, image, frameProps)
            added += 1
            await progress(Double(added) / Double(count) * 0.95)
        }
        try Task.checkCancellation()
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "MediaTools", code: 6, userInfo: [NSLocalizedDescriptionKey: "Could not write GIF."])
        }
    }

    private func finish(_ out: URL, label: String) {
        busy = false; progress = 1
        lastOutput = out
        let size = (try? out.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        let before = url.flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize } ?? 0
        let f = { (n: Int) in ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file) }
        status = "\(label): \(out.lastPathComponent) (\(f(before)) → \(f(size)))"
    }
}

struct MediaVideoToolsView: View {
    @ObservedObject var model = MediaVideoModel.shared
    @State private var targeted = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(spacing: 8) {
                ZStack {
                    if let player = model.player {
                        VideoPlayer(player: player)
                    } else {
                        Rectangle().fill(.black.opacity(0.4))
                        Text("Drop a video here").foregroundStyle(.secondary)
                    }
                }
                .frame(minHeight: 220)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(targeted ? Theme.accent : .clear, lineWidth: 2))
                .onDrop(of: [.fileURL], isTargeted: $targeted) { providers in
                    guard let p = providers.first else { return false }
                    _ = p.loadObject(ofClass: URL.self) { url, _ in
                        if let url { Task { @MainActor in model.load(url) } }
                    }
                    return true
                }
                if model.url != nil, model.duration > 0 {
                    VStack(spacing: 4) {
                        HStack {
                            Text("Start \(MediaVideoModel.clock(model.start))").monospacedDigit()
                            Button("Use playhead") { model.setStartToPlayhead() }.controlSize(.small)
                            Spacer()
                            Text("\(MediaVideoModel.clock(model.clipLength)) selected").foregroundStyle(.secondary).monospacedDigit()
                            Spacer()
                            Button("Use playhead") { model.setEndToPlayhead() }.controlSize(.small)
                            Text("End \(MediaVideoModel.clock(model.end))").monospacedDigit()
                        }
                        .font(.caption)
                        Slider(value: Binding(get: { model.start }, set: { model.start = min($0, model.end - 0.1); model.seek(to: model.start) }),
                               in: 0...max(model.duration, 0.2))
                        Slider(value: Binding(get: { model.end }, set: { model.end = max($0, model.start + 0.1); model.seek(to: model.end) }),
                               in: 0...max(model.duration, 0.2))
                    }
                }
                HStack {
                    Text(model.status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    Spacer()
                    if let out = model.lastOutput {
                        Button("Reveal") { NSWorkspace.shared.activateFileViewerSelecting([out]) }.controlSize(.small)
                    }
                }
                if model.busy {
                    HStack { ProgressView(value: model.progress); Button("Cancel") { model.cancelExport() }.controlSize(.small) }
                }
            }
            .frame(minWidth: 330)

            Form {
                Section("Source") {
                    Button("Choose Video…") { model.choose() }
                }
                Section("Trim") {
                    Button("Trim to selection (no re-encode)") { model.trim() }
                        .disabled(model.url == nil || model.busy || !model.trimmed)
                }
                Section("Compress") {
                    Picker("Quality", selection: $model.preset) { ForEach(MediaVideoPreset.allCases) { Text($0.rawValue).tag($0) } }
                    Toggle("Remove audio", isOn: $model.muteAudio).disabled(!model.hasAudio)
                    Button("Compress to MP4") { model.compress() }.disabled(model.url == nil || model.busy)
                }
                Section("GIF") {
                    Stepper("Frame rate: \(model.gifFPS) fps", value: $model.gifFPS, in: 4...24, step: 2)
                    Stepper("Width: \(model.gifWidth) px", value: $model.gifWidth, in: 160...1280, step: 80)
                    Button("Export selection as GIF") { model.exportGIF() }.disabled(model.url == nil || model.busy)
                    if model.clipLength > 60 { Text("GIFs are limited to 60 s.").font(.caption).foregroundStyle(.orange) }
                }
                Section("Audio") {
                    Button("Extract audio (M4A)") { model.extractAudio() }.disabled(model.url == nil || model.busy || !model.hasAudio)
                }
                Text("Originals are never changed; each export is a new file beside the source.").font(.caption).foregroundStyle(.secondary)
            }
            .formStyle(.grouped)
            .frame(width: 300)
        }
        .padding(10)
    }
}
