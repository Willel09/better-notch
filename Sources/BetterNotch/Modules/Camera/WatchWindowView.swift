import SwiftUI
import ScreenCaptureKit

/// Keep only a single preview frame in memory. Never resume capture on re-opening.
struct WatchWindowView: View {
    @State private var windows: [SCWindow] = []
    @State private var selected: SCWindow?
    @State private var frame: CGImage?
    @State private var message = "Choose a window to preview while this tab is open."
    @State private var refresh = 0

    var body: some View {
        VStack(spacing: 6) {
            HStack {
                Menu(selected.map(title) ?? "Choose window") {
                    ForEach(windows, id: \.windowID) { window in
                        Button(title(window)) { frame = nil; selected = window }
                    }
                }.disabled(windows.isEmpty)
                NotchIconButton(symbol: "arrow.clockwise", help: "Refresh windows") { refresh += 1 }
                if selected != nil { Button("Stop") { stop() } }
            }
            ZStack {
                RoundedRectangle(cornerRadius: 12).fill(Theme.card)
                if let frame {
                    Image(decorative: frame, scale: 1).resizable().scaledToFit()
                } else if selected != nil {
                    ProgressView().controlSize(.small)
                } else {
                    VStack {
                        Text(message).foregroundStyle(Theme.secondary).font(.caption)
                        if !CGPreflightScreenCaptureAccess() {
                            Button("Grant Screen Recording access") { Permissions.request(.screenRecording) }
                        }
                    }
                }
            }.clipShape(RoundedRectangle(cornerRadius: 12))
        }
        .task(id: refresh) { await listWindows() }
        .task(id: selected?.windowID) { if let selected { await preview(selected) } }
        .onDisappear { stop(); windows.removeAll() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidSleepNotification)) { _ in stop() }
    }

    private func title(_ window: SCWindow) -> String {
        [window.owningApplication?.applicationName, window.title].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " — ")
    }

    private func stop() {
        selected = nil
        frame = nil
    }

    @MainActor private func listWindows() async {
        guard CGPreflightScreenCaptureAccess() else {
            stop()
            windows = []
            message = "Allow screen recording, then refresh."
            return
        }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            try Task.checkCancellation()
            windows = content.windows.filter {
                $0.windowLayer == 0 && $0.owningApplication != nil &&
                $0.owningApplication?.processID != ProcessInfo.processInfo.processIdentifier &&
                $0.frame.width > 80 && $0.frame.height > 60
            }.sorted { title($0) < title($1) }
            message = windows.isEmpty ? "No windows available." : "Select a window above. Preview ends when this tab closes."
        } catch {
            if !Task.isCancelled { message = error.localizedDescription }
        }
    }

    @MainActor private func preview(_ window: SCWindow) async {
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        let scale = min(960 / window.frame.width, 320 / window.frame.height)
        config.width = max(2, Int(window.frame.width * scale))
        config.height = max(2, Int(window.frame.height * scale))
        config.showsCursor = false
        do {
            while !Task.isCancelled {
                let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                guard !Task.isCancelled, selected?.windowID == window.windowID else { return }
                frame = image
                try await Task.sleep(for: .seconds(2))
            }
        } catch {
            guard !Task.isCancelled, selected?.windowID == window.windowID else { return }
            stop()
            message = "Window unavailable. Refresh to choose another."
        }
    }
}
