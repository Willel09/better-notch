import AppKit
@preconcurrency import AVFoundation
import SwiftUI

/// Mirror tab: live camera preview. The session runs only while the tab is on screen,
/// so the camera light stays off the rest of the time.
@MainActor
final class CameraModule: NotchModule, ObservableObject {
    let id = "camera"
    let title = "Mirror"
    let symbol = "camera.fill"
    let category = ModuleCategory.utilities
    let summary = "Check your camera in the notch before a call."
    let hasNotchTab = true
    let defaultEnabled = false
    let permissions: [PermissionKind] = [.camera]
    let preferredHeight: CGFloat = 170

    @Published private(set) var authorized = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
    @Published private(set) var running = false
    @Published private(set) var noCamera = false

    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "bn.camera.session")
    private var enabled = false
    private var visiblePreviews = 0
    private var authorizationPending = false

    func start() {
        enabled = true
        startPreviewIfNeeded()
    }

    func previewAppeared() {
        visiblePreviews += 1
        if visiblePreviews == 1 { startPreviewIfNeeded() }
    }

    private func startPreviewIfNeeded() {
        guard enabled, visiblePreviews > 0 else { return }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            authorized = true
            startSession()
        case .notDetermined:
            guard !authorizationPending else { return }
            authorizationPending = true
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.authorizationPending = false
                        self.authorized = granted
                        if granted, self.enabled, self.visiblePreviews > 0 { self.startSession() }
                    }
                }
            }
        default:
            authorized = false
        }
    }

    func previewDisappeared() {
        guard visiblePreviews > 0 else { return }
        visiblePreviews -= 1
        if visiblePreviews == 0 { stopSession() }
    }

    func stop() {
        enabled = false
        stopSession()
    }

    private func startSession() {
        let session = self.session
        sessionQueue.async { [weak self] in
            if session.inputs.isEmpty {
                session.beginConfiguration()
                session.sessionPreset = .medium
                if let device = AVCaptureDevice.default(for: .video),
                   let input = try? AVCaptureDeviceInput(device: device),
                   session.canAddInput(input) {
                    session.addInput(input)
                }
                session.commitConfiguration()
            }
            let hasCamera = !session.inputs.isEmpty
            if hasCamera && !session.isRunning { session.startRunning() }
            let isRunning = session.isRunning
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.enabled, self.visiblePreviews > 0 else { return }
                    self.running = isRunning
                    self.noCamera = !hasCamera
                }
            }
        }
    }

    private func stopSession() {
        let session = self.session
        sessionQueue.async { [weak self] in
            if session.isRunning { session.stopRunning() }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.running = false }
            }
        }
    }

    func notchView() -> AnyView { AnyView(CameraNotchView(module: self)) }
}

private struct CameraNotchView: View {
    @ObservedObject var module: CameraModule

    var body: some View {
        NotchCard(padding: 0) {
            ZStack {
                if !module.authorized {
                    PermissionNeededView(kind: .camera).padding(10)
                } else if module.noCamera {
                    VStack(spacing: 6) {
                        Image(systemName: "video.slash")
                            .font(.system(size: 22))
                            .foregroundStyle(Theme.tertiary)
                        Text("No camera found")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.secondary)
                    }
                } else {
                    CameraPreview(session: module.session, running: module.running)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
                }
            }
        }
        .onAppear { module.previewAppeared() }
        .onDisappear { module.previewDisappeared() }
    }
}

/// Hosts AVCaptureVideoPreviewLayer. `running` is only passed so SwiftUI calls `updateNSView`
/// once the session has a connection, which is when mirroring can be applied.
private struct CameraPreview: NSViewRepresentable {
    let session: AVCaptureSession
    let running: Bool

    func makeNSView(context: Context) -> CameraPreviewNSView {
        CameraPreviewNSView(session: session)
    }

    func updateNSView(_ view: CameraPreviewNSView, context: Context) {
        view.applyMirror()
    }
}

private final class CameraPreviewNSView: NSView {
    private let session: AVCaptureSession

    init(session: AVCaptureSession) {
        self.session = session
        super.init(frame: .zero)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        return nil
    }

    override func makeBackingLayer() -> CALayer {
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        return layer
    }

    override func layout() {
        super.layout()
        applyMirror()
    }

    /// Mirrored like a real mirror, so left and right match what you see when you move.
    func applyMirror() {
        guard let connection = (layer as? AVCaptureVideoPreviewLayer)?.connection,
              connection.isVideoMirroringSupported else { return }
        connection.automaticallyAdjustsVideoMirroring = false
        connection.isVideoMirrored = true
    }
}
