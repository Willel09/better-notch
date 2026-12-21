import AppKit
import SwiftUI

/// Where captures live and helpers to name/list them. Originals are never overwritten.
enum CaptureStore {
    static let folderKey = prefKey("capture", "folder")

    static var screenshotFolder: URL {
        let custom = UserDefaults.standard.string(forKey: folderKey) ?? ""
        if !custom.isEmpty { return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true) }
        let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory() + "/Pictures")
        return pictures.appendingPathComponent("Better Notch", isDirectory: true)
    }

    static var recordingFolder: URL {
        let custom = UserDefaults.standard.string(forKey: folderKey) ?? ""
        if !custom.isEmpty { return screenshotFolder }
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory() + "/Movies")
        return movies.appendingPathComponent("Better Notch", isDirectory: true)
    }

    /// A fresh, non-colliding URL like "Screenshot 2026-01-02 at 10.11.12.png".
    static func newURL(prefix: String, ext: String, in folder: URL) -> URL {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return unique(folder.appendingPathComponent("\(prefix) \(f.string(from: Date())).\(ext)"))
    }

    /// Adds " 2", " 3" … until the name is free.
    static func unique(_ url: URL) -> URL {
        var candidate = url
        var n = 2
        let base = url.deletingPathExtension().lastPathComponent
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = url.deletingLastPathComponent().appendingPathComponent("\(base) \(n)").appendingPathExtension(url.pathExtension)
            n += 1
        }
        return candidate
    }

    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "tiff", "tif", "gif", "bmp", "webp"]
    static let videoExtensions: Set<String> = ["mov", "mp4", "m4v"]

    /// Newest files in the capture folders (images and videos).
    static func recent(limit: Int = 24) -> [URL] {
        var seen = Set<String>()
        let folders = [screenshotFolder, recordingFolder].filter { seen.insert($0.path).inserted }
        var items: [(URL, Date)] = []
        for folder in folders {
            let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]
            let urls = (try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])) ?? []
            for u in urls where imageExtensions.contains(u.pathExtension.lowercased()) || videoExtensions.contains(u.pathExtension.lowercased()) {
                guard let values = try? u.resourceValues(forKeys: keys),
                      values.isRegularFile == true, values.isSymbolicLink != true else { continue }
                let d = values.contentModificationDate ?? .distantPast
                items.append((u, d))
            }
        }
        return items.sorted { $0.1 > $1.1 }.prefix(limit).map(\.0)
    }

    static func isVideo(_ url: URL) -> Bool { videoExtensions.contains(url.pathExtension.lowercased()) }
    static func isImage(_ url: URL) -> Bool { imageExtensions.contains(url.pathExtension.lowercased()) }

    @discardableResult
    static func copyImageToPasteboard(_ image: NSImage) -> Bool {
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.writeObjects([image])
    }

    static func pngData(_ image: NSImage) -> Data? {
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }

    /// Reads an image from the clipboard if there is one.
    static func clipboardImage() -> NSImage? {
        NSImage(pasteboard: NSPasteboard.general)
    }
}

/// Full-screen drag-to-select overlay. Returns the rect in AppKit global screen coordinates (nil = canceled).
@MainActor
final class CaptureRegionSelector {
    private static var current: CaptureRegionSelector?
    static func cancel() { current?.finish(nil) }
    private var windows: [NSWindow] = []
    private var completion: ((CGRect?) -> Void)?

    static func select(_ done: @escaping (CGRect?) -> Void) {
        current?.finish(nil)
        let selector = CaptureRegionSelector()
        current = selector
        selector.completion = done
        selector.show()
    }

    private func show() {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { finish(nil); return }
        for screen in screens {
            let w = CapSelectionWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
            w.level = .screenSaver
            w.isOpaque = false
            w.backgroundColor = .clear
            w.hasShadow = false
            w.isReleasedWhenClosed = false
            w.ignoresMouseEvents = false
            let view = CapSelectionView(frame: NSRect(origin: .zero, size: screen.frame.size))
            view.onFinish = { [weak self] rect in self?.finish(rect) }
            w.contentView = view
            w.setFrame(screen.frame, display: true)
            w.makeKeyAndOrderFront(nil)
            w.makeFirstResponder(view)
            windows.append(w)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    private func finish(_ rect: CGRect?) {
        guard completion != nil else { return }
        windows.forEach { $0.orderOut(nil) }
        windows.removeAll()
        let done = completion
        completion = nil
        if CaptureRegionSelector.current === self { CaptureRegionSelector.current = nil }
        done?(rect)
    }
}

private final class CapSelectionWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

private final class CapSelectionView: NSView {
    var onFinish: ((CGRect?) -> Void)?
    private var start: NSPoint?
    private var current: NSPoint?

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    private var selection: NSRect? {
        guard let s = start, let c = current else { return nil }
        return NSRect(x: min(s.x, c.x), y: min(s.y, c.y), width: abs(s.x - c.x), height: abs(s.y - c.y))
    }

    override func mouseDown(with event: NSEvent) {
        start = convert(event.locationInWindow, from: nil)
        current = start
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        current = clampedPoint(event)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        current = clampedPoint(event)
        guard let sel = selection, sel.width > 8, sel.height > 8, let window else { onFinish?(nil); return }
        let screenRect = window.convertToScreen(convert(sel, to: nil))
        onFinish?(screenRect)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onFinish?(nil) } else { super.keyDown(with: event) }
    }

    private func clampedPoint(_ event: NSEvent) -> NSPoint {
        let point = convert(event.locationInWindow, from: nil)
        return NSPoint(x: min(max(point.x, bounds.minX), bounds.maxX),
                       y: min(max(point.y, bounds.minY), bounds.maxY))
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.35).setFill()
        bounds.fill()
        guard let sel = selection else { return }
        NSGraphicsContext.current?.compositingOperation = .clear
        sel.fill()
        NSGraphicsContext.current?.compositingOperation = .sourceOver
        NSColor.white.withAlphaComponent(0.9).setStroke()
        let path = NSBezierPath(rect: sel)
        path.lineWidth = 1
        path.stroke()
        let label = "\(Int(sel.width)) × \(Int(sel.height))" as NSString
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
                                                    .foregroundColor: NSColor.white]
        let size = label.size(withAttributes: attrs)
        let box = NSRect(x: sel.minX, y: max(sel.minY - size.height - 8, 2), width: size.width + 10, height: size.height + 4)
        NSColor.black.withAlphaComponent(0.7).setFill()
        NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4).fill()
        label.draw(at: NSPoint(x: box.minX + 5, y: box.minY + 2), withAttributes: attrs)
    }
}

extension NSScreen {
    /// 1-based index in the order `screencapture -D` expects (main first).
    var captureDisplayIndex: Int { (NSScreen.screens.firstIndex(of: self) ?? 0) + 1 }
}
