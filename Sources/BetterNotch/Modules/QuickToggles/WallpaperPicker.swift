import AppKit
import UniformTypeIdentifiers

@MainActor
enum WallpaperPicker {
    static func choose(_ target: NSScreen? = nil) {
        guard let screen = target ?? NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main else { return }
        let panel = NSOpenPanel()
        panel.title = "Wallpaper • \(screen.localizedName)"
        panel.prompt = "Set Wallpaper"
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try NSWorkspace.shared.setDesktopImageURL(url, for: screen, options: [:])
            } catch {
                NSAlert(error: error).runModal()
            }
        }
    }
}
