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
    private var loadTask: Task<Void, Never>?
    private var exportTask: Task<Void, Never>?
    private var activeSession: AVAssetExportSession?
    private var exportID = UUID()

    var trimmed: Bool { duration > 0 && (start > 0 || end < duration) }
    var clipLength: Double { max(0, end - start) }
    var ready: Bool { url != nil && duration > 0 && !busy }

    func choose() {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie]
        if p.runModal() == .OK, let u = p.url { load(u) }
    }

    func load(_ u: URL) {
        guard !busy else { status = "Wait for the current export to finish, or cancel it."; return }
        loadTask?.cancel()
        lastOutput = nil
        url = nil
        duration = 0; start = 0; end = 0
        hasAudio = false
        status = "Loading…"
        player?.pause()
        player = nil
        let asset = AVURLAsset(url: u)
        loadTask = Task {
            do {
                let d = try await asset.load(.duration).seconds
                let video = try await asset.loadTracks(withMediaType: .video)
                let audio = try await asset.loadTracks(withMediaType: .audio)
                try Task.checkCancellation()
                guard d.isFinite, d > 0, !video.isEmpty, try await asset.load(.isPlayable) else {
                    throw NSError(domain: "MediaTools", code: 10, userInfo: [NSLocalizedDescriptionKey: "Select a playable file with a video track."])
                }
                try Task.checkCancellation()
                url = u
                player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
                hasAudio = !audio.isEmpty
                duration = d
                start = 0; end = duration
                status = "\(u.lastPathComponent) · \(MediaVideoModel.clock(duration))"
            } catch {
                guard !Task.isCancelled else { return }
                status = "Could not read video: \(error.localizedDescription)"
            }
            loadTask = nil
        }
    }

    func seek(to t: Double) {
        player?.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func setStart(_ t: Double) {
        guard ready, t.isFinite else { return }
        start = min(max(0, t), max(0, end - min(0.1, duration)))
    }

    func setEnd(_ t: Double) {
        guard ready, t.isFinite else { return }
        end = min(duration, max(t, start + min(0.1, duration)))
    }

    func setStartToPlayhead() { if let t = player?.currentTime().seconds { setStart(t) } }
    func setEndToPlayhead() { if let t = player?.currentTime().seconds { setEnd(t) } }

    static func clock(_ t: Double) -> String {
        guard t.isFinite, t >= 0, t < Double(Int.max) / 10 else { return "—" }
        let tenths = Int((t * 10).rounded(.down))
        let seconds = tenths / 10
        return "\(seconds / 60):" + String(format: "%02d.%d", seconds % 60, tenths % 10)
    }

    private var range: CMTimeRange {
        CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600), end: CMTime(seconds: end, preferredTimescale: 600))
    }

    private func outputURL(for url: URL, suffix: String, ext: String) -> URL {
        let name = url.deletingPathExtension().lastPathComponent + suffix
        return url.deletingLastPathComponent().appendingPathComponent(name).appendingPathExtension(ext)
    }

    // MARK: Operations

    /// Lossless cut (no re-encode) when possible.
    func trim() { export(presetName: AVAssetExportPresetPassthrough, suffix: " trimmed", mute: muteAudio, label: "Trimmed") }

    func compress() {
        export(presetName: preset.avPreset, suffix: " compressed", mute: muteAudio, label: "Compressed", ext: "mp4", type: .mp4)
    }

    func extractAudio() {
        export(presetName: AVAssetExportPresetAppleM4A, suffix: " audio", mute: false, label: "Audio extracted", ext: "m4a", type: .m4a)
    }

    /// Cancels any running export or GIF render and stops playback. Safe to call repeatedly.
    func shutdown() {
        loadTask?.cancel()
        loadTask = nil
        exportID = UUID()
        exportTask?.cancel()
        exportTask = nil
        activeSession?.cancelExport()
        activeSession = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        url = nil
        lastOutput = nil
        duration = 0; start = 0; end = 0
        hasAudio = false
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
        guard let url, ready else { return }
        busy = true; progress = 0; status = "Exporting…"
        let source = AVURLAsset(url: url)
        let fileExt = ext ?? (url.pathExtension.lowercased() == "mp4" ? "mp4" : "mov")
        let fileType = type ?? (fileExt == "mp4" ? .mp4 : .mov)
        let desired = outputURL(for: url, suffix: suffix, ext: fileExt)
        let timeRange = range
        let wantsRange = trimmed
        let id = UUID()
        exportID = id
        exportTask = Task {
            do {
                let work = try await Self.prepareWork()
                defer { Self.cleanup(work) }
                try Task.checkCancellation()
                var asset: AVAsset = source
                var exportRange: CMTimeRange? = wantsRange ? timeRange : nil
                if mute {
                    let comp = AVMutableComposition()
                    let tracks = try await source.loadTracks(withMediaType: .video)
                    guard let vt = tracks.first, let ct = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                        throw NSError(domain: "MediaTools", code: 1, userInfo: [NSLocalizedDescriptionKey: "No video track."])
                    }
                    let fullDuration = try await source.load(.duration)
                    let trackRange = try await vt.load(.timeRange)
                    let r = (exportRange ?? CMTimeRange(start: .zero, duration: fullDuration)).intersection(trackRange)
                    guard r.isValid, !r.isEmpty else {
                        throw NSError(domain: "MediaTools", code: 11, userInfo: [NSLocalizedDescriptionKey: "There are no video frames in the selected range."])
                    }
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
                guard session.supportedFileTypes.contains(fileType) else {
                    throw NSError(domain: "MediaTools", code: 12, userInfo: [NSLocalizedDescriptionKey: "This video cannot be exported as \(fileExt.uppercased()) with the selected settings."])
                }
                session.outputFileType = fileType
                if let exportRange { session.timeRange = exportRange }
                session.shouldOptimizeForNetworkUse = true
                activeSession = session
                let poll = Task { @MainActor in
                    while !Task.isCancelled, self.exportID == id {
                        self.progress = Double(session.progress)
                        try? await Task.sleep(for: .milliseconds(250))
                    }
                }
                await withTaskCancellationHandler {
                    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in session.exportAsynchronously { c.resume() } }
                } onCancel: { session.cancelExport() }
                poll.cancel()
                try Task.checkCancellation()
                guard session.status == .completed else {
                    throw session.error ?? NSError(domain: "MediaTools", code: 3, userInfo: [NSLocalizedDescriptionKey: "Export failed."])
                }
                let output = try await Self.publish(temp, desired: desired, source: url)
                guard exportID == id else { return }
                finish(output.0, label: label, sizes: output.1)
            } catch {
                guard exportID == id else { return }
                status = Task.isCancelled ? "Export canceled." : "Failed: \(error.localizedDescription)"
            }
            busy = false
            activeSession = nil
            exportTask = nil
        }
    }

    /// Streams frames one at a time (bounded memory) and refuses jobs that would not fit the memory budget.
    func exportGIF() {
        guard let url, ready, clipLength > 0, clipLength <= 60 else { return }
        busy = true; progress = 0; status = "Rendering GIF…"
        let desired = outputURL(for: url, suffix: "", ext: "gif")
        let fps = gifFPS, width = gifWidth
        let from = start, length = clipLength
        let id = UUID()
        exportID = id
        exportTask = Task {
            do {
                let work = try await Self.prepareWork()
                defer { Self.cleanup(work) }
                try Task.checkCancellation()
                let temp = work.appendingPathComponent("clip.gif")
                try await Self.renderGIF(source: url, to: temp, from: from, length: length, fps: fps, width: width) { p in
                    await MainActor.run {
                        if self.exportID == id, !Task.isCancelled { self.progress = p }
                    }
                }
                try Task.checkCancellation()
                let output = try await Self.publish(temp, desired: desired, source: url)
                guard exportID == id else { return }
                finish(output.0, label: "GIF saved", sizes: output.1)
            } catch {
                guard exportID == id else { return }
                status = Task.isCancelled ? "GIF export canceled." : "Failed: \(error.localizedDescription)"
            }
            busy = false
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
            if size.width.isFinite, size.height.isFinite, abs(size.width) > 1 {
                aspect = abs(size.height) / abs(size.width)
            }
        }
        let height = min(10_000, max(1, ceil(Double(width) * aspect)))
        let frameBytes = Double(width) * height * 4
        let budget = 192.0 * 1024 * 1024
        guard count <= 600, Double(count) * frameBytes <= budget else {
            let maxFrames = max(1, Int(min(600, budget / frameBytes)))
            throw NSError(domain: "MediaTools", code: 8, userInfo: [NSLocalizedDescriptionKey:
                "Too large for a GIF (\(count) frames). Keep it under \(maxFrames) frames: shorten the selection or lower the frame rate or width."])
        }
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: CGFloat(width), height: height)
        let tol = CMTime(seconds: 0.5 / Double(fps), preferredTimescale: 600)
        gen.requestedTimeToleranceBefore = tol
        gen.requestedTimeToleranceAfter = tol
        guard let dest = CGImageDestinationCreateWithURL(out as CFURL, UTType.gif.identifier as CFString, count, nil) else {
            throw NSError(domain: "MediaTools", code: 4, userInfo: [NSLocalizedDescriptionKey: "Could not create GIF."])
        }
        CGImageDestinationSetProperties(dest, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        let frameProps = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 1.0 / Double(fps)]] as CFDictionary
        for i in 0..<count {
            try Task.checkCancellation()
            let t = CMTime(seconds: from + Double(i) / Double(fps), preferredTimescale: 600)
            let image = try await gen.image(at: t).image
            CGImageDestinationAddImage(dest, image, frameProps)
            await progress(Double(i + 1) / Double(count) * 0.95)
        }
        try Task.checkCancellation()
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "MediaTools", code: 6, userInfo: [NSLocalizedDescriptionKey: "Could not write GIF."])
        }
    }

    nonisolated private static func prepareWork() async throws -> URL {
        try Task.checkCancellation()
        return try makeWorkDir()
    }

    nonisolated private static func cleanup(_ work: URL) {
        Task.detached { try? FileManager.default.removeItem(at: work) }
    }

    nonisolated private static func publish(_ temp: URL, desired: URL, source: URL) async throws -> (URL, String) {
        let out = try moveWithoutOverwriting(temp, to: desired)
        let before = try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize
        let after = try? out.resourceValues(forKeys: [.fileSizeKey]).fileSize
        func formatted(_ size: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file) }
        let sizes = before.flatMap { before in after.map { " (\(formatted(before)) → \(formatted($0)))" } } ?? ""
        return (out, sizes)
    }

    private func finish(_ out: URL, label: String, sizes: String) {
        busy = false; progress = 1
        lastOutput = out
        status = "\(label): \(out.lastPathComponent)\(sizes)"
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
                            Button("Use playhead") { model.setStartToPlayhead() }
                                .controlSize(.small).accessibilityLabel("Set start to playhead")
                            Spacer()
                            Text("\(MediaVideoModel.clock(model.clipLength)) selected").foregroundStyle(.secondary).monospacedDigit()
                            Spacer()
                            Button("Use playhead") { model.setEndToPlayhead() }
                                .controlSize(.small).accessibilityLabel("Set end to playhead")
                            Text("End \(MediaVideoModel.clock(model.end))").monospacedDigit()
                        }
                        .font(.caption)
                        Slider(value: Binding(get: { model.start }, set: { model.setStart($0); model.seek(to: model.start) }),
                               in: 0...model.duration).accessibilityLabel("Selection start")
                        Slider(value: Binding(get: { model.end }, set: { model.setEnd($0); model.seek(to: model.end) }),
                               in: 0...model.duration).accessibilityLabel("Selection end")
                    }
                    .disabled(model.busy)
                }
                HStack {
                    Text(model.status).font(.caption).foregroundStyle(.secondary).lineLimit(2).help(model.status)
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
                    Button("Choose Video…") { model.choose() }.disabled(model.busy)
                }
                Section("Trim") {
                    Button("Trim to selection (no re-encode)") { model.trim() }
                        .disabled(!model.ready || !model.trimmed)
                }
                Section("Compress") {
                    Picker("Quality", selection: $model.preset) { ForEach(MediaVideoPreset.allCases) { Text($0.rawValue).tag($0) } }
                    Toggle("Remove audio", isOn: $model.muteAudio).disabled(!model.hasAudio)
                    Button("Compress to MP4") { model.compress() }.disabled(!model.ready)
                }
                Section("GIF") {
                    Stepper("Frame rate: \(model.gifFPS) fps", value: $model.gifFPS, in: 4...24, step: 2)
                    Stepper("Width: \(model.gifWidth) px", value: $model.gifWidth, in: 160...1280, step: 80)
                    Button("Export selection as GIF") { model.exportGIF() }.disabled(!model.ready || model.clipLength > 60)
                    if model.clipLength > 60 { Text("Select 60 seconds or less to export a GIF.").font(.caption).foregroundStyle(.orange) }
                }
                Section("Audio") {
                    Button("Extract audio (M4A)") { model.extractAudio() }.disabled(!model.ready || !model.hasAudio)
                }
                Text("Originals are never changed; each export is a new file beside the source.").font(.caption).foregroundStyle(.secondary)
            }
            .formStyle(.grouped)
            .frame(width: 300)
        }
        .padding(10)
        .onDisappear { model.player?.pause() }
    }
}
