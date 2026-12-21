import AppKit
import Carbon.HIToolbox
import SwiftUI
import Vision

private enum CaptureAction: String, CaseIterable, Identifiable {
    case color, text, qr, screenshot

    var id: String { rawValue }
    var title: String {
        switch self {
        case .color: "Pick Color"
        case .text: "Text from Screen"
        case .qr: "Read QR Code"
        case .screenshot: "Screenshot Area"
        }
    }

    var symbol: String {
        switch self {
        case .color: "eyedropper"
        case .text: "text.viewfinder"
        case .qr: "qrcode.viewfinder"
        case .screenshot: "camera.viewfinder"
        }
    }

    var shortcutKey: String { prefKey("capture", "\(rawValue)Shortcut") }
    var defaultShortcut: Shortcut {
        let code = switch self {
        case .color: kVK_ANSI_1
        case .text: kVK_ANSI_2
        case .qr: kVK_ANSI_3
        case .screenshot: kVK_ANSI_4
        }
        let flags: NSEvent.ModifierFlags = [.control, .shift]
        return Shortcut(keyCode: UInt32(code), modifiers: flags.rawValue)
    }
}

private enum CaptureColorFormat: String, CaseIterable, Identifiable {
    case hex = "HEX", rgb = "RGB", hsl = "HSL", swiftUI = "SwiftUI"
    var id: String { rawValue }

    func string(for color: NSColor) -> String {
        let red = Double(color.redComponent), green = Double(color.greenComponent), blue = Double(color.blueComponent)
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
    let summary = "Pick colors, copy text from the screen, read QR codes and capture screenshots."
    let hasNotchTab = true
    let preferredHeight: CGFloat = 120
    let permissions: [PermissionKind] = [.screenRecording]

    @AppStorage(prefKey("capture", "colorFormat")) fileprivate var format: CaptureColorFormat = .hex
    @AppStorage(prefKey("capture", "colorHistory")) private var savedColors = ""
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
        colors = Array(savedColors.split(separator: ",").map(String.init).prefix(8))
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
        LiveActivityCenter.shared.remove(id)
    }

    func notchView() -> AnyView { AnyView(CaptureNotchView(module: self)) }
    func settingsView() -> AnyView? { AnyView(CaptureSettingsView(module: self)) }

    func quickActions() -> [QuickAction] {
        CaptureAction.allCases.map { action in
            QuickAction(id: "\(id).\(action.rawValue)", title: action.title, symbol: action.symbol) { [weak self] in
                self?.run(action)
            }
        }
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
        guard active, !busy else { return }
        qrURL = nil
        if action != .color, !Permissions.isGranted(.screenRecording) {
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
        let pasteboardCount = NSPasteboard.general.changeCount
        let command = CaptureCommand()
        self.command = command
        let worker = Task.detached(priority: .userInitiated) { command.capture(action) }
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
            case .screenshot:
                if NSPasteboard.general.changeCount != pasteboardCount, NSPasteboard.general.canReadObject(forClasses: [NSImage.self], options: nil) {
                    self.feedback("Copied image", detail: "Screenshot copied to the clipboard.", symbol: action.symbol)
                } else {
                    self.status = "No screenshot copied."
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

    private func feedback(_ label: String, detail: String, symbol: String) {
        status = detail
        LiveActivityCenter.shared.flash(LiveActivity(
            id: id,
            leading: AnyView(Image(systemName: symbol).foregroundStyle(Theme.accent)),
            trailing: AnyView(Text(label).font(.system(size: 10, weight: .semibold)).lineLimit(1))
        ))
    }
}

private enum CaptureResult: Sendable {
    case canceled, screenshot, text(String), message(String, String)
}

private final class CaptureCommand: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var canceled = false

    func cancel() {
        lock.withLock {
            canceled = true
            if let process, process.isRunning { process.terminate() }
        }
    }

    func capture(_ action: CaptureAction) -> CaptureResult {
        if action == .screenshot {
            return run(["-i", "-c"]) ?? .screenshot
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
                return .message("Capture failed", "macOS did not complete the capture. Check Screen Recording access and try again.")
            }
            return nil
        } catch {
            return .message("Capture failed", error.localizedDescription)
        }
    }
}

private struct CaptureNotchView: View {
    @ObservedObject var module: CaptureModule

    var body: some View {
        NotchCard {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 8) {
                    ForEach(CaptureAction.allCases) { action in
                        Button { module.run(action) } label: {
                            Label(action.title, systemImage: action.symbol)
                                .frame(maxWidth: .infinity, minHeight: 25)
                        }
                        .buttonStyle(.bordered)
                        .disabled(module.busy)
                    }
                }
                HStack(spacing: 6) {
                    Text("Recent colors").foregroundStyle(Theme.secondary)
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
                        .help("Copy \(hex) as \(module.format.rawValue)")
                    }
                    Spacer()
                    Text(module.format.rawValue).foregroundStyle(Theme.secondary)
                }
                HStack {
                    Text(module.status).foregroundStyle(Theme.secondary).lineLimit(1).help(module.status)
                    Spacer()
                    if let url = module.qrURL {
                        Button("Open Link") { NSWorkspace.shared.open(url) }
                            .buttonStyle(.borderless)
                            .help(url.absoluteString)
                    }
                }
            }
        }
        .font(.system(size: 11))
    }
}

private struct CaptureSettingsView: View {
    @ObservedObject var module: CaptureModule

    var body: some View {
        Form {
            Picker("Copy colors as", selection: $module.format) {
                ForEach(CaptureColorFormat.allCases) { format in Text(format.rawValue).tag(format) }
            }
            Section("Global shortcuts") {
                ForEach(CaptureAction.allCases) { action in
                    LabeledContent(action.title) {
                        if module.unavailableShortcuts.contains(action) {
                            Image(systemName: "exclamationmark.triangle")
                                .help("This shortcut could not be registered. Choose another combination.")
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
