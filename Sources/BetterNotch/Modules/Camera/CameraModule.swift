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
    let summary = "Check your camera or watch a selected window in the notch."
    let hasNotchTab = true
    let defaultEnabled = false
    let permissions: [PermissionKind] = [.camera, .screenRecording]
    @Published var watchMode = false
    let preferredHeight: CGFloat = 214

    @Published private(set) var authorized = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
    @Published private(set) var running = false
    @Published private(set) var noCamera = false
    @Published private(set) var cameraFailed = false
    @Published private(set) var requestingAccess = false

    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "bn.camera.session")
    private var enabled = false
    private var visiblePreviews = 0
    private var sessionGeneration = 0

    func start() {
        enabled = true
        startPreviewIfNeeded()
    }

    func previewAppeared() {
        visiblePreviews += 1
        if visiblePreviews == 1 { startPreviewIfNeeded() }
    }

    fileprivate func startPreviewIfNeeded() {
        guard enabled, visiblePreviews > 0, !watchMode else { return }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            authorized = true
            startSession()
        case .notDetermined:
            guard !requestingAccess else { return }
            requestingAccess = true
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.requestingAccess = false
                        self.authorized = granted
                        if granted { self.startPreviewIfNeeded() }
                    }
                }
            }
        default:
            authorized = false
            if running { stopSession() }
        }
    }

    func previewDisappeared() {
        guard visiblePreviews > 0 else { return }
        visiblePreviews -= 1
        if visiblePreviews == 0 { stopSession() }
    }

    func stop() {
        enabled = false
        watchMode = false
        stopSession()
    }

    private func startSession() {
        sessionGeneration += 1
        let generation = sessionGeneration
        let session = self.session
        sessionQueue.async { [weak self] in
            if session.inputs.isEmpty {
                session.beginConfiguration()
                if session.canSetSessionPreset(.medium) { session.sessionPreset = .medium }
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
                    guard let self, self.sessionGeneration == generation else { return }
                    self.running = isRunning
                    self.noCamera = !hasCamera
                    self.cameraFailed = hasCamera && !isRunning
                }
            }
        }
    }

    private func stopSession() {
        sessionGeneration += 1
        running = false
        noCamera = false
        cameraFailed = false
        let session = self.session
        sessionQueue.async {
            if session.isRunning { session.stopRunning() }
            session.beginConfiguration()
            session.inputs.forEach { session.removeInput($0) }
            session.commitConfiguration()
        }
    }

    func notchView() -> AnyView { AnyView(MirrorSwitcher(module: self)) }

    func quickActions() -> [QuickAction] {
        [QuickAction(id: "camera.mirror", title: "Open Camera Mirror", symbol: "camera") { [weak self] in
            self?.show(watch: false)
        }, QuickAction(id: "camera.watch", title: "Watch a Window", symbol: "macwindow") { [weak self] in
            self?.show(watch: true)
        }]
    }

    private func show(watch: Bool) {
        guard enabled else { return }
        watchMode = watch
        Notch.open(tab: id)
    }

    func settingsView() -> AnyView? {
        AnyView(Form {
            Section("Mirror") {
                Text("The camera runs only while the mirror is visible.")
                Button("Open Camera Privacy Settings") { Permissions.openPane("Privacy_Camera") }
            }
            Section("Watch a Window") {
                Text("Choose a window to see a still preview that refreshes every two seconds while this tab is visible.")
                Button("Manage Screen Recording Access") { Permissions.request(.screenRecording) }
            }
        }.formStyle(.grouped))
    }
}

private struct MirrorSwitcher: View {
    @ObservedObject var module: CameraModule
    var body: some View {
        VStack(spacing: 6) {
            NotchHeader("Camera", subtitle: module.watchMode ? "Window preview" : "Mirror", chip: { EmptyView() }) {
                NotchChip("Mirror", symbol: "person.crop.square", selected: !module.watchMode) { module.watchMode = false }
                NotchChip("Watch", symbol: "macwindow", selected: module.watchMode) { module.watchMode = true }
            }
            if module.watchMode { WatchWindowView() }
            else { CameraNotchView(module: module) }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
    }
}

private struct CameraNotchView: View {
    @ObservedObject var module: CameraModule

    var body: some View {
        Group {
            ZStack {
                if module.requestingAccess {
                    ProgressView("Waiting for Camera access…").controlSize(.small)
                } else if !module.authorized {
                    VStack(spacing: 4) {
                        PermissionNeededView(kind: .camera)
                        NotchPillButton(title: "Open Camera Privacy Settings", prominent: false) { Permissions.openPane("Privacy_Camera") }
                    }.padding(8)
                } else if module.noCamera || module.cameraFailed {
                    VStack(spacing: 6) {
                        Image(systemName: "video.slash")
                            .font(.system(size: 22))
                            .foregroundStyle(Theme.tertiary)
                        Text(module.noCamera ? "No usable camera found" : "Camera could not start")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.secondary)
                        NotchPillButton(title: "Try Again") { module.startPreviewIfNeeded() }
                    }
                } else if module.running {
                    CameraPreview(session: module.session, running: module.running)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
                } else {
                    ProgressView("Starting camera…").controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .font(.system(size: 12))
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.row))
        }
        .onAppear { module.previewAppeared() }
        .onDisappear { module.previewDisappeared() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            module.startPreviewIfNeeded()
        }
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
