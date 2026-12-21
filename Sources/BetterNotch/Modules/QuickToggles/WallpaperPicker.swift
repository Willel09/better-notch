import AppKit
import UniformTypeIdentifiers

@MainActor
final class WallpaperPicker {
    private var currentPanel: NSOpenPanel?

    func stop() {
        let panel = currentPanel
        currentPanel = nil
        panel?.cancel(nil)
    }

    func choose(_ target: NSScreen? = nil) {
        if let currentPanel { currentPanel.makeKeyAndOrderFront(nil); return }
        guard let screen = target ?? NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main else { return }
        let displayID = screen.displayID
        let panel = NSOpenPanel()
        currentPanel = panel
        panel.title = "Wallpaper • \(screen.localizedName)"
        panel.prompt = "Set Wallpaper"
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { [weak self, weak panel] response in
            guard let self, let panel, self.currentPanel === panel else { return }
            self.currentPanel = nil
            guard response == .OK, let url = panel.url else { return }
            guard let screen = NSScreen.screens.first(where: { $0.displayID == displayID }) else {
                let alert = NSAlert()
                alert.messageText = "The selected display is no longer connected."
                alert.runModal()
                return
            }
            do {
                try NSWorkspace.shared.setDesktopImageURL(url, for: screen, options: [:])
            } catch {
                NSAlert(error: error).runModal()
            }
        }
    }
}
