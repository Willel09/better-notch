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

    private var process: Process?
    private var timer: Timer?
    private var startedAt = Date()
    @Published private var preparing = false
    private var token = UUID()
    private var onFinish: ((URL?, String?) -> Void)?
    private let liveID = "capture.recording"

    var busy: Bool { preparing || isRecording || countdown > 0 }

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
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(380))
                guard self?.token == t else { return }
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
        Task { [weak self] in
            var remaining = seconds
            while remaining > 0 {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.token == t, self.countdown > 0 else { return }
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
        Task {
            let file = await Task.detached {
                CaptureStore.newURL(prefix: "Screen Recording", ext: "mov", in: CaptureStore.recordingFolder)
            }.value
            guard token == t else { return }
            run(file: file, rect: rect, microphone: microphone, systemAudio: systemAudio, showClicks: showClicks, token: t)
        }
    }

    private func run(file: URL, rect: CGRect?, microphone: Bool, systemAudio: Bool, showClicks: Bool, token t: UUID) {
        var args = ["-v", "-x"]
        if microphone { args.append("-g") }
        if systemAudio { args.append("-A") }
        if showClicks { args.append("-k") }
        if let rect, let primary = NSScreen.screens.first {
            // screencapture wants top-left-origin global coordinates.
            let y = primary.frame.maxY - rect.maxY
            args.append("-R\(Int(rect.minX)),\(Int(y)),\(Int(rect.width)),\(Int(rect.height))")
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
                MainActor.assumeIsolated { self?.finished(status: status, file: file, token: t) }
            }
        }
        process = p
        Task {
            do {
                try await Task.detached { try p.run() }.value
            } catch {
                guard token == t, process === p else { return }
                process = nil
                preparing = false
                onFinish?(nil, "Could not start recording: \(error.localizedDescription)")
                onFinish = nil
                return
            }
            guard token == t, process === p else {
                if p.isRunning { p.interrupt() }
                return
            }
            didStart()
        }
    }

    private func didStart() {
        preparing = false
        countdown = 0
        isRecording = true
        startedAt = Date()
        elapsed = 0
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        tick()
    }

    private func tick() {
        elapsed = Date().timeIntervalSince(startedAt)
        let text = CaptureRecorder.format(elapsed)
        LiveActivityCenter.shared.set(LiveActivity(
            id: liveID, priority: 90,
            leading: AnyView(Image(systemName: "record.circle.fill").foregroundStyle(.red)),
            trailing: AnyView(Text(text).font(.system(size: 11, weight: .semibold)).monospacedDigit())))
    }

    func shutdown() {
        onFinish = nil
        timer?.invalidate()
        timer = nil
        LiveActivityCenter.shared.remove(liveID)
        stop()
    }

    func stop() {
        if preparing || countdown > 0 {
            token = UUID()
            preparing = false
            process = nil
            CaptureRegionSelector.cancel()
            countdown = 0
            LiveActivityCenter.shared.remove(liveID)
            onFinish?(nil, "Recording canceled.")
            onFinish = nil
            return
        }
        guard let process, process.isRunning else { return }
        process.interrupt() // SIGINT: screencapture finalizes the movie file
    }

    private func finished(status: Int32, file: URL, token t: UUID) {
        guard token == t else { return }
        preparing = false
        timer?.invalidate()
        timer = nil
        process = nil
        isRecording = false
        LiveActivityCenter.shared.remove(liveID)
        Task {
            let size = await Task.detached {
                (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            }.value
            guard token == t else { return }
            if size > 0 {
                onFinish?(file, nil)
            } else {
                onFinish?(nil, status == 0 ? "Nothing was recorded." : "Recording failed. Check Screen Recording access.")
            }
            onFinish = nil
        }
    }

    static func format(_ t: TimeInterval) -> String {
        let s = Int(t)
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}
