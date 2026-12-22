import SwiftUI
import ScreenCaptureKit

/// Keep only a single preview frame in memory. Never resume capture on re-opening.
struct WatchWindowView: View {
    @State private var windows: [SCWindow] = []
    @State private var selected: SCWindow?
    @State private var frame: CGImage?
    @State private var message = "Choose a window to preview while this tab is open."
    @State private var refresh = 0
    @State private var hasAccess = CGPreflightScreenCaptureAccess()
    @State private var loading = false

    var body: some View {
        VStack(spacing: 6) {
            HStack {
                let label = selected.map(title) ?? "Choose window"
                Menu {
                    ForEach(windows, id: \.windowID) { window in
                        Button(title(window)) { frame = nil; selected = window }
                    }
                } label: {
                    NotchChip(label, symbol: "macwindow", chevron: true)
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .disabled(windows.isEmpty)
                .notchHelp(label)
                NotchIconButton(symbol: "arrow.clockwise", size: 22, help: "Refresh windows") { refresh += 1 }
                    .accessibilityLabel("Refresh windows")
                    .disabled(loading)
                Spacer()
                if selected != nil { NotchPillButton(title: "Stop", symbol: "stop.fill", prominent: false) { stop() } }
            }
            ZStack {
                RoundedRectangle(cornerRadius: 12).fill(Theme.row)
                if let frame {
                    Image(decorative: frame, scale: 1).resizable().scaledToFit()
                        .accessibilityLabel("Window preview")
                } else if selected != nil || loading {
                    ProgressView(selected == nil ? "Finding windows…" : "Loading preview…").controlSize(.small)
                } else if !hasAccess {
                    PermissionNeededView(kind: .screenRecording).padding(6)
                } else {
                    Text(message).foregroundStyle(Theme.secondary).font(.system(size: 12))
                        .lineLimit(2).notchHelp(message).padding(8)
                }
            }.clipShape(RoundedRectangle(cornerRadius: 12))
        }
        .task(id: refresh) { await listWindows() }
        .task(id: selected?.windowID) { if let selected { await preview(selected) } }
        .onDisappear { stop(); windows.removeAll() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if hasAccess != CGPreflightScreenCaptureAccess() { refresh += 1 }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidSleepNotification)) { _ in stop() }
    }

    private func title(_ window: SCWindow) -> String {
        let parts = [window.owningApplication?.applicationName, window.title].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? "Window \(window.windowID)" : parts.joined(separator: " — ")
    }

    private func stop() {
        selected = nil
        frame = nil
    }

    @MainActor private func listWindows() async {
        hasAccess = CGPreflightScreenCaptureAccess()
        guard hasAccess else {
            loading = false
            stop()
            windows = []
            message = "Allow screen recording, then refresh."
            return
        }
        loading = true
        defer { if !Task.isCancelled { loading = false } }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            try Task.checkCancellation()
            windows = content.windows.filter {
                $0.windowLayer == 0 && $0.owningApplication != nil &&
                $0.owningApplication?.processID != ProcessInfo.processInfo.processIdentifier &&
                $0.frame.width > 80 && $0.frame.height > 60
            }.sorted { title($0) < title($1) }
            if let selected, !windows.contains(where: { $0.windowID == selected.windowID }) { stop() }
            message = windows.isEmpty ? "No windows available." : "Select a window above. Preview ends when this tab closes."
        } catch {
            if !Task.isCancelled {
                stop()
                windows = []
                message = "Could not list windows: \(error.localizedDescription)"
            }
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
