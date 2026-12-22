import AppKit
import Carbon.HIToolbox
import SwiftUI
import Vision

private enum CaptureAction: String, CaseIterable, Identifiable {
    case color, text, qr, screenshot
    case record, annotate, pin, file, pinClipboard, annotateClipboard, library

    var id: String { rawValue }
    var title: String {
        switch self {
        case .color: "Pick Color"
        case .text: "Text from Screen"
        case .qr: "Read QR Code"
        case .screenshot: "Screenshot Area"
        case .record: "Record Screen"
        case .annotate: "Screenshot & Annotate"
        case .pin: "Pin Screen Area"
        case .file: "Screenshot to File"
        case .pinClipboard: "Pin Clipboard Image"
        case .annotateClipboard: "Annotate Clipboard Image"
        case .library: "Media Tools"
        }
    }

    var symbol: String {
        switch self {
        case .color: "eyedropper"
        case .text: "text.viewfinder"
        case .qr: "qrcode.viewfinder"
        case .screenshot: "camera.viewfinder"
        case .record: "record.circle"
        case .annotate: "pencil.and.scribble"
        case .pin: "pin"
        case .file: "photo.badge.arrow.down"
        case .pinClipboard: "pin.square"
        case .annotateClipboard: "square.and.pencil"
        case .library: "film.stack"
        }
    }

    /// Needs the system screen picker / Screen Recording permission.
    var needsScreen: Bool {
        switch self {
        case .text, .qr, .screenshot, .annotate, .pin, .file, .record: true
        default: false
        }
    }

    var shortcutKey: String { prefKey("capture", "\(rawValue)Shortcut") }
    var defaultShortcut: Shortcut? {
        let code: Int
        switch self {
        case .color: code = kVK_ANSI_1
        case .text: code = kVK_ANSI_2
        case .qr: code = kVK_ANSI_3
        case .screenshot: code = kVK_ANSI_4
        case .record: code = kVK_ANSI_5
        case .annotate: code = kVK_ANSI_6
        case .pin: code = kVK_ANSI_7
        default: return nil
        }
        let flags: NSEvent.ModifierFlags = [.control, .shift]
        return Shortcut(keyCode: UInt32(code), modifiers: flags.rawValue)
    }
}

private enum CaptureColorFormat: String, CaseIterable, Identifiable {
    case hex = "HEX", rgb = "RGB", hsl = "HSL", swiftUI = "SwiftUI"
    var id: String { rawValue }

    func string(for color: NSColor) -> String {
        func channel(_ value: CGFloat) -> Double { Double(min(1, max(0, value))) }
        let red = channel(color.redComponent), green = channel(color.greenComponent), blue = channel(color.blueComponent)
        let r = Int((red * 255).rounded()), g = Int((green * 255).rounded()), b = Int((blue * 255).rounded())
        let locale = Locale(identifier: "en_US_POSIX")
        switch self {
        case .hex: return String(format: "#%02X%02X%02X", r, g, b)
        case .rgb: return "rgb(\(r), \(g), \(b))"
        case .swiftUI:
            return String(format: "Color(red: %.4f, green: %.4f, blue: %.4f)", locale: locale, red, green, blue)
        case .hsl:
            let high = max(red, green, blue), low = min(red, green, blue)
            let lightness = (high + low) / 2
            let delta = high - low
            var hue = 0.0, saturation = 0.0
            if delta > 0 {
                saturation = delta / (1 - abs(2 * lightness - 1))
                if high == red { hue = (green - blue) / delta }
                else if high == green { hue = (blue - red) / delta + 2 }
                else { hue = (red - green) / delta + 4 }
                if hue < 0 { hue += 6 }
            }
            return String(format: "hsl(%.1f, %.1f%%, %.1f%%)", locale: locale, hue * 60, saturation * 100, lightness * 100)
        }
    }
}

@MainActor
final class CaptureModule: NotchModule, ObservableObject {
    let id = "capture"
    let title = "Capture"
    let symbol = "viewfinder"
    let category = ModuleCategory.utilities
    let summary = "Screenshots with annotation and pinning, screen recording, OCR, QR, color picker, plus image and video tools."
    let hasNotchTab = true
    let preferredHeight: CGFloat = 192
    let permissions: [PermissionKind] = [.screenRecording]

    @AppStorage(prefKey("capture", "colorFormat")) fileprivate var format: CaptureColorFormat = .hex
    @AppStorage(prefKey("capture", "colorHistory")) private var savedColors = ""
    @AppStorage(prefKey("capture", "saveScreenshots")) fileprivate var saveScreenshots = false
    @AppStorage(prefKey("capture", "recordTarget")) fileprivate var recordTarget: CaptureRecordTarget = .fullScreen
    @AppStorage(prefKey("capture", "recordMic")) fileprivate var recordMic = false
    @AppStorage(prefKey("capture", "recordSystemAudio")) fileprivate var recordSystemAudio = false
    @AppStorage(prefKey("capture", "recordClicks")) fileprivate var recordClicks = true
    @AppStorage(prefKey("capture", "recordDelay")) fileprivate var recordDelay = 3
    @AppStorage(prefKey("capture", "folder")) fileprivate var folder = ""
    @AppStorage(prefKey("capture", "openAfterRecord")) fileprivate var openAfterRecord = true
    @Published fileprivate private(set) var colors: [String] = []
    @Published fileprivate private(set) var status = "Choose a capture tool."
    @Published fileprivate private(set) var qrURL: URL?
    @Published fileprivate private(set) var busy = false
    @Published fileprivate private(set) var unavailableShortcuts: Set<CaptureAction> = []

    private var hotkeys: [CaptureAction: HotKey] = [:]
    private var pending: Task<Void, Never>?
    private var worker: Task<CaptureResult, Never>?
    private var command: CaptureCommand?
    private var sampler: NSColorSampler?
    private var active = false
    private var captureID = UUID()

    func start() {
        active = true
        var seen = Set<String>()
        colors = Array(savedColors.split(separator: ",").map(String.init)
            .filter { NSColor(hex: $0) != nil && seen.insert($0).inserted }.prefix(8))
        CaptureAction.allCases.forEach(register)
    }

    func stop() {
        active = false
        hotkeys.removeAll()
        unavailableShortcuts.removeAll()
        captureID = UUID()
        pending?.cancel()
        pending = nil
        worker?.cancel()
        command?.cancel()
        busy = worker != nil || sampler != nil
        qrURL = nil
        status = "Choose a capture tool."
        CaptureRecorder.shared.shutdown()
        CapturePinManager.closeAll()
        CaptureEditorWindow.closeAll()
        MediaToolsHub.close()
        LiveActivityCenter.shared.remove(id)
    }

    func notchView() -> AnyView { AnyView(CaptureNotchView(module: self)) }
    func settingsView() -> AnyView? { AnyView(CaptureSettingsView(module: self)) }

    func widgetView() -> AnyView? { AnyView(CaptureWidgetView(module: self)) }

    func quickActions() -> [QuickAction] {
        var list = CaptureAction.allCases.map { action in
            let recording = action == .record
            return QuickAction(id: "\(id).\(action.rawValue)", title: recording ? "Start / Stop Recording" : action.title,
                        symbol: action.symbol, keywords: ["capture", "screenshot", "record", "pin", "annotate"],
                        isOn: recording ? { CaptureRecorder.shared.isRecording } : nil) { [weak self] in
                self?.run(action)
            }
        }
        list.append(QuickAction(id: "\(id).closePins", title: "Close All Pins", symbol: "pin.slash", keywords: ["unpin"]) { [weak self] in
            guard self?.active == true else { return }
            self?.closePins()
        })
        list.append(QuickAction(id: "\(id).restorePins", title: "Restore Pin Interaction", symbol: "cursorarrow.click") { [weak self] in
            guard self?.active == true else { return }
            CapturePinManager.restoreInteraction()
        })
        list.append(QuickAction(id: "\(id).batchImages", title: "Convert / Watermark Images", symbol: "photo.stack",
                                 keywords: ["batch", "resize", "heic", "jpeg", "png", "pdf"]) { [weak self] in
            guard self?.active == true else { return }
            MediaToolsHub.open(tab: .images)
        })
        list.append(QuickAction(id: "\(id).video", title: "Trim / Compress Video, Make GIF", symbol: "film",
                                 keywords: ["trim", "compress", "gif", "mp4"]) { [weak self] in
            guard self?.active == true else { return }
            MediaToolsHub.open(tab: .video)
        })
        return list
    }

    fileprivate func register(_ action: CaptureAction) {
        hotkeys[action] = nil
        unavailableShortcuts.remove(action)
        guard active, let shortcut = Shortcut.load(action.shortcutKey, default: action.defaultShortcut) else { return }
        hotkeys[action] = HotKey(keyCode: shortcut.keyCode, modifiers: shortcut.flags) { [weak self] in
            self?.run(action)
        }
        if hotkeys[action] == nil { unavailableShortcuts.insert(action) }
    }

    fileprivate func run(_ action: CaptureAction) {
        guard active else { return }
        // No-screen actions run right away.
        switch action {
        case .library:
            MediaToolsHub.open(tab: .library)
            return
        case .pinClipboard:
            if !CapturePinManager.pinClipboard() { feedback("No image", detail: "The clipboard has no image.", symbol: action.symbol) }
            return
        case .annotateClipboard:
            if let image = CaptureStore.clipboardImage() { CaptureEditorWindow.open(image: image) }
            else { feedback("No image", detail: "The clipboard has no image.", symbol: action.symbol) }
            return
        case .record:
            toggleRecording()
            return
        default: break
        }
        guard !busy, !CaptureRecorder.shared.busy else { return }
        qrURL = nil
        if action.needsScreen, !Permissions.isGranted(.screenRecording) {
            feedback("Access needed", detail: "Grant Screen Recording access, then try again.", symbol: "lock.shield")
            Permissions.request(.screenRecording)
            return
        }

        busy = true
        status = "\(action.title)…"
        let token = UUID()
        captureID = token
        LiveActivityCenter.shared.remove(id)
        Notch.collapse()
        pending = Task { [weak self] in
            // Let the notch's collapse animation finish before showing the system picker.
            try? await Task.sleep(for: .milliseconds(420))
            guard !Task.isCancelled, let self else { return }
            self.pending = nil
            if action == .color { self.pickColor(token: token) }
            else { self.captureScreen(action, token: token) }
        }
    }

    // MARK: Recording

    fileprivate func toggleRecording() {
        guard active, !busy else { return }
        let recorder = CaptureRecorder.shared
        if recorder.busy { recorder.stop(); return }
        guard Permissions.isGranted(.screenRecording) else {
            feedback("Access needed", detail: "Grant Screen Recording access, then try again.", symbol: "lock.shield")
            Permissions.request(.screenRecording)
            return
        }
        status = "Recording starts…"
        recorder.start(target: recordTarget, microphone: recordMic, systemAudio: recordSystemAudio,
                        showClicks: recordClicks, delay: recordTarget == .area ? 0 : min(10, max(0, recordDelay))) { [weak self] url, message in
            guard let self else { return }
            if let url, message == nil {
                self.feedback("Recording saved", detail: "Saved \(url.lastPathComponent)", symbol: "record.circle")
                NSWorkspace.shared.activateFileViewerSelecting([url])
                if self.openAfterRecord { MediaToolsHub.open(tab: .video, video: url) }
            } else {
                self.feedback("Recording", detail: message ?? "Recording ended.", symbol: "record.circle")
                if let url { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
        }
    }

    private func pickColor(token: UUID) {
        let picker = NSColorSampler()
        sampler = picker
        picker.show { [weak self] color in
            Task { @MainActor in
                guard let self else { return }
                self.sampler = nil
                self.busy = false
                guard token == self.captureID else { return }
                guard let color = color?.usingColorSpace(.sRGB) else {
                    self.status = "Color picker canceled."
                    return
                }
                let hex = CaptureColorFormat.hex.string(for: color)
                self.colors = Array(([hex] + self.colors.filter { $0 != hex }).prefix(8))
                self.savedColors = self.colors.joined(separator: ",")
                self.copyColor(hex)
            }
        }
    }

    fileprivate func copyColor(_ hex: String) {
        guard let color = NSColor(hex: hex) else { return }
        let value = format.string(for: color)
        copy(value)
        feedback("Copied color", detail: "Copied \(value)", symbol: "eyedropper")
    }

    private func captureScreen(_ action: CaptureAction, token: UUID) {
        let command = CaptureCommand()
        self.command = command
        let saveFolder = CaptureStore.screenshotFolder
        let toFile = saveScreenshots
        let worker = Task.detached(priority: .userInitiated) { command.capture(action, saveFolder: saveFolder, saveToFile: toFile) }
        self.worker = worker
        Task { [weak self] in
            let result = await worker.value
            guard let self else { return }
            self.worker = nil
            self.command = nil
            self.busy = false
            guard token == self.captureID else { return }
            switch result {
            case .canceled:
                self.status = "Capture canceled."
            case .clipboard(let data, let url):
                if let image = NSImage(data: data), CaptureStore.copyImageToPasteboard(image) {
                    if let url {
                        self.feedback("Saved & copied", detail: "Saved \(url.lastPathComponent) and copied it.", symbol: action.symbol)
                        return
                    }
                    self.feedback("Copied image", detail: "Screenshot copied to the clipboard.", symbol: action.symbol)
                } else {
                    self.feedback("Copy failed", detail: url.map { "Saved \($0.lastPathComponent), but could not copy the screenshot." }
                                  ?? "Could not copy the screenshot.", symbol: action.symbol)
                }
            case .file(let url):
                switch action {
                case .annotate:
                    self.status = "Annotating \(url.lastPathComponent)"
                    CaptureEditorWindow.open(url: url)
                case .file:
                    self.feedback("Saved", detail: "Saved \(url.lastPathComponent)", symbol: action.symbol)
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                default: break
                }
            case .imageData(let data):
                if let image = NSImage(data: data), CapturePinManager.pin(image: image) {
                    self.feedback("Pinned", detail: "Pinned. Drag to move, scroll to resize, right-click for more.", symbol: action.symbol)
                } else {
                    self.status = "Could not read the capture."
                }
            case .text(let value):
                self.copy(value)
                if action == .qr, let url = URL(string: value),
                   let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
                   let host = url.host, !host.isEmpty {
                    self.qrURL = url
                }
                let label = action == .qr ? "Copied QR" : "Copied text"
                let detail = self.qrURL.map { "QR link copied: \($0.host ?? $0.absoluteString)" }
                    ?? (action == .qr ? "QR payload copied to the clipboard." : "Recognized text copied to the clipboard.")
                self.feedback(label, detail: detail, symbol: action.symbol)
                if self.qrURL != nil { Notch.open(tab: self.id) }
            case .message(let label, let detail):
                self.feedback(label, detail: detail, symbol: action.symbol)
            }
        }
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    fileprivate func feedback(_ label: String, detail: String, symbol: String) {
        status = detail
        LiveActivityCenter.shared.flash(LiveActivity(
            id: id,
            leading: AnyView(Image(systemName: symbol).foregroundStyle(Theme.accent)),
            trailing: AnyView(Text(label).font(.system(size: 10, weight: .semibold)).lineLimit(1))
        ))
    }

    fileprivate func chooseFolder() {
        let p = NSOpenPanel()
        p.canChooseFiles = false; p.canChooseDirectories = true; p.canCreateDirectories = true
        if p.runModal() == .OK, let url = p.url { folder = url.path }
    }

    fileprivate func closePins() {
        guard CapturePinManager.count > 0 else { return }
        let alert = NSAlert()
        alert.messageText = "Close all pins?"
        alert.informativeText = "Clipboard or screen pins that you haven’t saved will be discarded."
        alert.addButton(withTitle: "Close All Pins").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn { CapturePinManager.closeAll() }
    }
}

private enum CaptureResult: Sendable {
    case canceled, clipboard(Data, URL?), text(String), message(String, String), file(URL), imageData(Data)
}

private final class CaptureCommand: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var canceled = false

    func cancel() {
        DispatchQueue.global(qos: .userInitiated).async { self.cancelProcess() }
    }

    private func cancelProcess() {
        lock.withLock {
            canceled = true
            if let process, process.isRunning { process.terminate() }
        }
    }

    func capture(_ action: CaptureAction, saveFolder: URL, saveToFile: Bool) -> CaptureResult {
        switch action {
        case .screenshot, .file, .annotate, .pin:
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                defer { try? FileManager.default.removeItem(at: directory) }
                let image = directory.appendingPathComponent("capture.png")
                if let failure = run(["-i", "-x", image.path]) { return failure }
                guard !Task.isCancelled, FileManager.default.fileExists(atPath: image.path) else { return .canceled }
                if action == .pin { return .imageData(try Data(contentsOf: image)) }
                let clipboard = action == .screenshot ? try Data(contentsOf: image) : nil
                if let clipboard, !saveToFile { return .clipboard(clipboard, nil) }
                let output = CaptureStore.newURL(prefix: "Screenshot", ext: "png", in: saveFolder)
                let url = try MediaVideoModel.moveWithoutOverwriting(image, to: output)
                if let clipboard { return .clipboard(clipboard, url) }
                return .file(url)
            } catch {
                return .message("Capture failed", error.localizedDescription)
            }
        default:
            break
        }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("BetterNotch-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: directory) }
            let image = directory.appendingPathComponent("capture.png")
            if let failure = run(["-i", "-x", image.path]) { return failure }
            guard !Task.isCancelled, FileManager.default.fileExists(atPath: image.path) else { return .canceled }

            let handler = VNImageRequestHandler(url: image)
            if action == .qr {
                let request = VNDetectBarcodesRequest()
                request.symbologies = [.qr]
                try handler.perform([request])
                if let payload = request.results?.compactMap(\.payloadStringValue).first { return .text(payload) }
                return .message("No QR code", "No readable QR code in the selected area.")
            }

            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.automaticallyDetectsLanguage = true
            try handler.perform([request])
            let lines = request.results?.compactMap { $0.topCandidates(1).first?.string } ?? []
            return lines.isEmpty ? .message("No text", "No text recognized in the selected area.") : .text(lines.joined(separator: "\n"))
        } catch {
            return .message("Capture failed", error.localizedDescription)
        }
    }

    private func run(_ arguments: [String]) -> CaptureResult? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            let started = try lock.withLock {
                guard !canceled else { return false }
                try process.run()
                self.process = process
                return true
            }
            guard started else { return .canceled }
            process.waitUntilExit()
            let wasCanceled = lock.withLock {
                self.process = nil
                return canceled
            }
            if wasCanceled { return .canceled }
            if process.terminationStatus != 0 {
                if PermissionsCheck.screenCaptureGranted { return .canceled }
                return .message("Capture failed", "macOS did not complete the capture. Check Screen Recording access and try again.")
            }
            return nil
        } catch {
            return .message("Capture failed", error.localizedDescription)
        }
    }
}

private enum PermissionsCheck {
    static var screenCaptureGranted: Bool { CGPreflightScreenCaptureAccess() }
}

// MARK: - Views

private struct CaptureTile: View {
    let title: String
    let symbol: String
    var tint: Color = .white
    var disabled = false
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) { tileLabel(title: title, symbol: symbol, tint: tint, hover: hover) }
            .buttonStyle(.plain).disabled(disabled).opacity(disabled ? 0.4 : 1)
            .onHover { hover = $0 }.notchHelp(title)
    }
}

@ViewBuilder
private func tileLabel(title: String, symbol: String, tint: Color, hover: Bool) -> some View {
    VStack(spacing: 5) {
        Image(systemName: symbol).font(.system(size: 18, weight: .medium)).foregroundStyle(tint)
        Text(title).font(.system(size: 10, weight: .semibold)).lineLimit(1).foregroundStyle(.white)
    }
    .frame(maxWidth: .infinity, minHeight: 48)
    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(hover ? Theme.cardHover : Theme.row))
    .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
}

private struct CaptureNotchView: View {
    @ObservedObject var module: CaptureModule
    @ObservedObject private var recorder = CaptureRecorder.shared
    @State private var hasScreenAccess = CGPreflightScreenCaptureAccess()

    var body: some View {
        let idle = module.busy || recorder.busy
        VStack(alignment: .leading, spacing: 8) {
            NotchHeader("Capture", subtitle: module.status.isEmpty ? nil : module.status) {
                if recorder.isRecording {
                    NotchChip(CaptureRecorder.format(recorder.elapsed), symbol: "record.circle", tint: Theme.red)
                }
            } trailing: {
                if let url = module.qrURL {
                    NotchPillButton(title: "Open Link", symbol: "link") { NSWorkspace.shared.open(url) }
                        .notchHelp(url.absoluteString)
                }
                if !hasScreenAccess {
                    NotchPillButton(title: "Screen Access", symbol: "lock.open", prominent: false) { Permissions.request(.screenRecording) }
                }
                NotchChip(module.format.rawValue, symbol: "eyedropper")
            }
            HStack(spacing: 6) {
                ForEach([CaptureAction.color, .text, .qr, .screenshot]) { action in
                    CaptureTile(title: action.title, symbol: action.symbol, disabled: idle) { module.run(action) }
                }
                Button { module.toggleRecording() } label: {
                    tileLabel(title: recorder.finishing ? "Finalizing…" : recorder.isRecording ? "Stop" : recorder.countdown > 0 ? "Cancel (\(recorder.countdown))" : recorder.busy ? "Cancel" : "Record",
                              symbol: recorder.busy ? "stop.circle.fill" : "record.circle",
                              tint: recorder.busy ? Theme.red : .white, hover: false)
                }
                .buttonStyle(.plain).disabled(module.busy || recorder.finishing)
                CaptureTile(title: "Annotate", symbol: CaptureAction.annotate.symbol, disabled: idle) { module.run(.annotate) }
                Menu {
                    Button("Pin Screen Area") { module.run(.pin) }.disabled(idle)
                    Button("Pin Clipboard Image") { module.run(.pinClipboard) }
                    Button("Annotate Clipboard Image") { module.run(.annotateClipboard) }
                    Button("Screenshot to File") { module.run(.file) }.disabled(idle)
                    Button("Restore Pin Interaction") { CapturePinManager.restoreInteraction() }
                    Button("Close All Pins…") { module.closePins() }
                } label: {
                    tileLabel(title: "Pin & More", symbol: "pin", tint: .white, hover: false)
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                CaptureTile(title: "Media Tools", symbol: CaptureAction.library.symbol) { module.run(.library) }
            }
            Rectangle().fill(Theme.divider).frame(height: 0.5)
            HStack(spacing: 8) {
                NotchLabel(text: "Recent colors")
                if module.colors.isEmpty { Text("No colors yet").foregroundStyle(Theme.secondary) }
                ForEach(module.colors, id: \.self) { hex in
                    Button { module.copyColor(hex) } label: {
                        Circle()
                            .fill(Color(nsColor: NSColor(hex: hex) ?? .clear))
                            .overlay(Circle().strokeBorder(.white.opacity(0.35)))
                            .frame(width: 17, height: 17)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Copy \(hex)")
                    .notchHelp("Copy \(hex) as \(module.format.rawValue)")
                }
                Spacer()
            }
        }
        .font(.system(size: 11))
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            hasScreenAccess = CGPreflightScreenCaptureAccess()
        }
    }
}

private struct CaptureWidgetView: View {
    @ObservedObject var module: CaptureModule
    @ObservedObject private var recorder = CaptureRecorder.shared

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                NotchIconButton(symbol: "camera.viewfinder", size: 30, help: "Screenshot area") { module.run(.screenshot) }
                    .accessibilityLabel("Screenshot area").disabled(module.busy || recorder.busy)
                NotchIconButton(symbol: "pencil.and.scribble", size: 30, help: "Screenshot & annotate") { module.run(.annotate) }
                    .accessibilityLabel("Screenshot and annotate").disabled(module.busy || recorder.busy)
            }
            HStack(spacing: 6) {
                NotchIconButton(symbol: recorder.busy ? "stop.circle.fill" : "record.circle", size: 30,
                                help: recorder.isRecording ? "Stop recording" : recorder.busy ? "Cancel recording" : "Record screen",
                                tint: recorder.busy ? Theme.red : .white) { module.toggleRecording() }
                    .accessibilityLabel(recorder.finishing ? "Finalizing recording" : recorder.isRecording ? "Stop recording" : recorder.busy ? "Cancel recording" : "Record screen")
                    .disabled(module.busy || recorder.finishing)
                NotchIconButton(symbol: "pin", size: 30, help: "Pin screen area") { module.run(.pin) }
                    .accessibilityLabel("Pin screen area").disabled(module.busy || recorder.busy)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct CaptureSettingsView: View {
    @ObservedObject var module: CaptureModule

    var body: some View {
        Form {
            Section("Screenshots") {
                Picker("Copy colors as", selection: $module.format) {
                    ForEach(CaptureColorFormat.allCases) { format in Text(format.rawValue).tag(format) }
                }
                Toggle("Also save “Screenshot Area” to a file", isOn: $module.saveScreenshots)
                LabeledContent("Save folder") {
                    HStack {
                        Text(module.folder.isEmpty ? "Pictures/Better Notch" : (module.folder as NSString).abbreviatingWithTildeInPath)
                            .foregroundStyle(.secondary).lineLimit(1).notchHelp(module.folder.isEmpty ? "~/Pictures/Better Notch" : module.folder)
                        Button("Choose…") { module.chooseFolder() }
                        if !module.folder.isEmpty { Button("Reset") { module.folder = "" } }
                    }
                }
                Text("Annotating, “to File” and pinning never modify the original capture; edits are saved as new files.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Screen recording") {
                Picker("Records", selection: $module.recordTarget) {
                    ForEach(CaptureRecordTarget.allCases) { Text($0.rawValue).tag($0) }
                }
                Toggle("Show mouse clicks", isOn: $module.recordClicks)
                Toggle("Record microphone", isOn: $module.recordMic)
                Toggle("Record system audio", isOn: .constant(false))
                    .disabled(true)
                    .notchHelp("The macOS recorder used here cannot capture system audio. Use the microphone option or a virtual audio device as the input.")
                Text("System audio is not available: the built-in macOS recorder only supports the default input device.")
                    .font(.caption).foregroundStyle(.secondary)
                Stepper("Countdown (full screen): \(module.recordDelay) s", value: $module.recordDelay, in: 0...10)
                    .disabled(module.recordTarget != .fullScreen)
                Toggle("Open in Media Tools when finished", isOn: $module.openAfterRecord)
                Text("Full screen records the main display. Videos are saved to the chosen folder, or Movies/Better Notch by default. Microphone audio uses the default input device and may require Microphone permission. Press the record shortcut again to stop.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Permissions") {
                Text("Screen captures and recordings require Screen Recording access. Clipboard tools and the color picker are available separately.")
                    .foregroundStyle(.secondary)
                Button("Manage Screen Recording Access") { Permissions.request(.screenRecording) }
            }
            Section("Global shortcuts") {
                ForEach(CaptureAction.allCases) { action in
                    LabeledContent(action.title) {
                        if module.unavailableShortcuts.contains(action) {
                            Image(systemName: "exclamationmark.triangle")
                                .notchHelp("This shortcut could not be registered. Choose another combination.")
                                .accessibilityLabel("Shortcut unavailable")
                        }
                        ShortcutRecorder(key: action.shortcutKey, defaultShortcut: action.defaultShortcut) { _ in
                            module.register(action)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}
