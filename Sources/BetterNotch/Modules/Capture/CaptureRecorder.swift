import AppKit
import SwiftUI

enum CaptureRecordTarget: String, CaseIterable, Identifiable {
    case fullScreen = "Full screen", area = "Selected area"
    var id: String { rawValue }
}

/// Screen recording through the system `screencapture -v` tool (public, sandbox-friendly, no private API).
/// Stopping sends SIGINT, which makes screencapture finalize the .mov.
@MainActor
final class CaptureRecorder: ObservableObject {
    static let shared = CaptureRecorder()

    @Published private(set) var isRecording = false
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var countdown = 0
    @Published private(set) var finishing = false

    private var process: Process?
    private var timer: Timer?
    private var startedAt = ContinuousClock.now
    private let processQueue = DispatchQueue(label: "bn.capture.recorder")
    private var preparation: Task<Void, Never>?
    @Published private var preparing = false
    private var token = UUID()
    private var onFinish: ((URL?, String?) -> Void)?
    private let liveID = "capture.recording"

    var busy: Bool { preparing || isRecording || finishing }

    func start(target: CaptureRecordTarget, microphone: Bool, systemAudio: Bool, showClicks: Bool,
               delay: Int, finish: @escaping (URL?, String?) -> Void) {
        guard !busy else { return }
        preparing = true
        onFinish = finish
        let t = UUID()
        token = t
        let begin: (CGRect?) -> Void = { [weak self] rect in
            guard let self, self.token == t else { return }
            if target == .area, rect == nil { self.stop(); return }
            self.countDown(delay, token: t) { [weak self] in
                self?.launch(rect: rect, microphone: microphone, systemAudio: systemAudio, showClicks: showClicks, token: t)
            }
        }
        Notch.collapse()
        if target == .area {
            preparation = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(380))
                guard !Task.isCancelled, self?.token == t else { return }
                CaptureRegionSelector.select(begin)
            }
        } else {
            begin(nil)
        }
    }

    private func countDown(_ seconds: Int, token t: UUID, then go: @escaping () -> Void) {
        guard seconds > 0 else { go(); return }
        countdown = seconds
        publishCountdown()
        preparation = Task { [weak self] in
            var remaining = seconds
            while remaining > 0 {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, self.token == t, self.countdown > 0 else { return }
                remaining -= 1
                self.countdown = remaining
                self.publishCountdown()
            }
            guard let self, self.token == t else { return }
            LiveActivityCenter.shared.remove(self.liveID)
            go()
        }
    }

    private func publishCountdown() {
        guard countdown > 0 else { return }
        LiveActivityCenter.shared.set(LiveActivity(
            id: liveID, priority: 90,
            leading: AnyView(Image(systemName: "record.circle").foregroundStyle(.red)),
            trailing: AnyView(Text("Starting in \(countdown)").font(.system(size: 10, weight: .semibold)).monospacedDigit())))
    }

    private func launch(rect: CGRect?, microphone: Bool, systemAudio: Bool, showClicks: Bool, token t: UUID) {
        preparation = Task {
            do {
                let directory = try await Task.detached { try MediaVideoModel.makeWorkDir() }.value
                guard !Task.isCancelled, token == t else {
                    Self.removeWorkDirectory(directory)
                    return
                }
                preparation = nil
                run(file: directory.appendingPathComponent("recording.mov"), folder: CaptureStore.recordingFolder,
                    rect: rect, microphone: microphone, systemAudio: systemAudio, showClicks: showClicks, token: t)
            } catch {
                guard token == t else { return }
                complete(nil, "Could not prepare recording: \(error.localizedDescription)")
            }
        }
    }

    private func run(file: URL, folder: URL, rect: CGRect?, microphone: Bool, systemAudio: Bool, showClicks: Bool, token t: UUID) {
        var args = ["-v", "-x"]
        if microphone { args.append("-g") }
        // `screencapture` has no system-audio option (only -g/-G for an input device), so systemAudio is intentionally unused.
        _ = systemAudio
        if showClicks { args.append("-k") }
        if let rect, let primary = NSScreen.screens.first {
            // screencapture wants top-left-origin global coordinates.
            let y = primary.frame.maxY - rect.maxY
            args.append("-R\(Int(rect.minX)),\(Int(y)),\(Int(rect.width)),\(Int(rect.height))")
        } else {
            args.append("-D1")
        }
        args.append(file.path)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        p.terminationHandler = { [weak self] proc in
            let status = proc.terminationStatus
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.finished(status: status, file: file, folder: folder, token: t) }
            }
        }
        process = p
        processQueue.async { [weak self] in
            do {
                try p.run()
                Task { @MainActor in
                    guard let self, self.token == t, self.process === p, !self.finishing else { return }
                    self.didStart()
                }
            } catch {
                Self.removeWorkDirectory(file.deletingLastPathComponent())
                Task { @MainActor in
                    guard let self, self.token == t, self.process === p else { return }
                    self.complete(nil, "Could not start recording: \(error.localizedDescription)")
                }
            }
        }
    }

    private func didStart() {
        preparing = false
        countdown = 0
        isRecording = true
        startedAt = .now
        elapsed = 0
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        tick()
    }

    private func tick() {
        let duration = startedAt.duration(to: .now).components
        elapsed = Double(duration.seconds) + Double(duration.attoseconds) / 1e18
        let text = CaptureRecorder.format(elapsed)
        LiveActivityCenter.shared.set(LiveActivity(
            id: liveID, priority: 90,
            leading: AnyView(Image(systemName: "record.circle.fill").foregroundStyle(.red)),
            trailing: AnyView(Text(text).font(.system(size: 11, weight: .semibold)).monospacedDigit())))
    }

    func shutdown() {
        onFinish = nil
        stop()
    }

    func stop() {
        guard busy, !finishing else { return }
        if let process {
            finishing = true
            preparing = false
            isRecording = false
            clearIndicator()
            processQueue.async { if process.isRunning { process.interrupt() } }
        } else {
            token = UUID()
            preparation?.cancel()
            CaptureRegionSelector.cancel()
            complete(nil, "Recording canceled.")
        }
    }

    private func clearIndicator() {
        countdown = 0
        timer?.invalidate()
        timer = nil
        LiveActivityCenter.shared.remove(liveID)
    }

    private func complete(_ file: URL?, _ message: String?) {
        preparation = nil
        process = nil
        preparing = false
        finishing = false
        isRecording = false
        clearIndicator()
        let callback = onFinish
        onFinish = nil
        callback?(file, message)
    }

    private func finished(status: Int32, file: URL, folder: URL, token t: UUID) {
        guard token == t else { return }
        preparing = false
        finishing = true
        process = nil
        isRecording = false
        clearIndicator()
        Task {
            let result = await Task.detached { () -> (URL?, String?) in
                let work = file.deletingLastPathComponent()
                guard (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0 > 0 else {
                    try? FileManager.default.removeItem(at: work)
                    return (nil, status == 0 ? "Nothing was recorded." : "Recording failed. Check Screen Recording and audio access.")
                }
                let output = CaptureStore.newURL(prefix: "Screen Recording", ext: "mov", in: folder)
                do {
                    let saved = try MediaVideoModel.moveWithoutOverwriting(file, to: output)
                    try? FileManager.default.removeItem(at: work)
                    return (saved, nil)
                } catch {
                    return (file, "Could not save to the capture folder. A recovery copy is at \(file.path).")
                }
            }.value
            if token == t { complete(result.0, result.1) }
        }
    }

    nonisolated private static func removeWorkDirectory(_ directory: URL) {
        Task.detached {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    static func format(_ t: TimeInterval) -> String {
        let s = Int(t)
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}
