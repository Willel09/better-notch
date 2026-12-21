import AppKit

/// Floating, always-on-top image pins. Drag to move, scroll or pinch to resize, ⌥-scroll for opacity, right-click for more.
@MainActor
enum CapturePinManager {
    private static var panels: [CapPinPanel] = []

    static var count: Int { panels.count }

    static func pin(image: NSImage, source: URL? = nil) {
        let screen = NSScreen.main ?? NSScreen.screens[0]
        var size = image.size
        // Retina screenshots report pixel size / backing scale; shrink very large ones to fit comfortably.
        let maxSide = min(screen.visibleFrame.width, screen.visibleFrame.height) * 0.7
        if max(size.width, size.height) > maxSide { let f = maxSide / max(size.width, size.height); size = NSSize(width: size.width * f, height: size.height * f) }
        let offset = CGFloat(panels.count % 8) * 24
        let origin = NSPoint(x: screen.visibleFrame.midX - size.width / 2 + offset, y: screen.visibleFrame.midY - size.height / 2 - offset)
        let panel = CapPinPanel(image: image, source: source, frame: NSRect(origin: origin, size: size))
        panels.append(panel)
        panel.orderFrontRegardless()
    }

    static func pin(url: URL) {
        if let image = NSImage(contentsOf: url) { pin(image: image, source: url) }
    }

    @discardableResult
    static func pinClipboard() -> Bool {
        guard let image = CaptureStore.clipboardImage() else { return false }
        pin(image: image)
        return true
    }

    static func remove(_ panel: CapPinPanel) { panels.removeAll { $0 === panel } }

    static func closeAll() { panels.forEach { $0.close() }; panels.removeAll() }
}

final class CapPinPanel: NSPanel {
    let pinImage: NSImage
    let source: URL?
    private let originalSize: NSSize

    init(image: NSImage, source: URL?, frame: NSRect) {
        pinImage = image
        self.source = source
        originalSize = frame.size
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: false)
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        hidesOnDeactivate = false
        contentView = CapPinView(panel: self)
        contentAspectRatio = frame.size
    }

    override var canBecomeKey: Bool { true }

    override func close() {
        super.close()
        Task { @MainActor in CapturePinManager.remove(self) }
    }

    func resize(by factor: CGFloat) {
        let new = NSSize(width: max(60, frame.width * factor), height: max(60, frame.height * factor))
        let center = NSPoint(x: frame.midX, y: frame.midY)
        setFrame(NSRect(x: center.x - new.width / 2, y: center.y - new.height / 2, width: new.width, height: new.height), display: true)
    }

    func resetSize() {
        let center = NSPoint(x: frame.midX, y: frame.midY)
        setFrame(NSRect(x: center.x - originalSize.width / 2, y: center.y - originalSize.height / 2,
                        width: originalSize.width, height: originalSize.height), display: true, animate: true)
    }
}

private final class CapPinView: NSView {
    unowned let panel: CapPinPanel
    private var clickThrough = false

    init(panel: CapPinPanel) {
        self.panel = panel
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.masksToBounds = true
        layer?.borderColor = NSColor.white.withAlphaComponent(0.25).cgColor
        layer?.borderWidth = 0.5
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        panel.pinImage.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1)
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { panel.resetSize() } else { super.mouseDown(with: event) }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { panel.close() } else { super.keyDown(with: event) }
    }

    override func scrollWheel(with event: NSEvent) {
        let dy = event.scrollingDeltaY
        guard dy != 0 else { return }
        if event.modifierFlags.contains(.option) {
            panel.alphaValue = min(1, max(0.15, panel.alphaValue + dy * 0.01))
        } else {
            panel.resize(by: 1 + max(-0.2, min(0.2, dy * 0.01)))
        }
    }

    override func magnify(with event: NSEvent) { panel.resize(by: 1 + event.magnification) }

    override func menu(for event: NSEvent) -> NSMenu? {
        let m = NSMenu()
        func add(_ title: String, _ sel: Selector, _ obj: Any? = nil) {
            let i = NSMenuItem(title: title, action: sel, keyEquivalent: ""); i.target = self; i.representedObject = obj; m.addItem(i)
        }
        add("Copy Image", #selector(copyImage))
        add("Save Copy…", #selector(saveCopy))
        add("Annotate", #selector(annotate))
        if panel.source != nil { add("Reveal in Finder", #selector(reveal)) }
        m.addItem(.separator())
        let opacity = NSMenuItem(title: "Opacity", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for v in [100, 75, 50, 25] {
            let i = NSMenuItem(title: "\(v)%", action: #selector(setOpacity(_:)), keyEquivalent: "")
            i.target = self; i.representedObject = v; i.state = Int((panel.alphaValue * 100).rounded()) == v ? .on : .off
            sub.addItem(i)
        }
        opacity.submenu = sub
        m.addItem(opacity)
        add("Actual Size", #selector(actualSize))
        let click = NSMenuItem(title: "Click-through", action: #selector(toggleClickThrough), keyEquivalent: "")
        click.target = self; click.state = clickThrough ? .on : .off
        m.addItem(click)
        m.addItem(.separator())
        add("Close Pin", #selector(closePin))
        return m
    }

    @objc private func copyImage() { CaptureStore.copyImageToPasteboard(panel.pinImage) }
    @objc private func annotate() { let img = panel.pinImage; let src = panel.source; Task { @MainActor in CaptureEditorWindow.open(image: img, source: src) } }
    @objc private func reveal() { if let u = panel.source { NSWorkspace.shared.activateFileViewerSelecting([u]) } }
    @objc private func actualSize() { panel.resetSize() }
    @objc private func closePin() { panel.close() }
    @objc private func setOpacity(_ item: NSMenuItem) { panel.alphaValue = CGFloat((item.representedObject as? Int) ?? 100) / 100 }
    @objc private func toggleClickThrough() {
        clickThrough.toggle()
        panel.ignoresMouseEvents = clickThrough
        if clickThrough { panel.alphaValue = min(panel.alphaValue, 0.7) } // visual cue; use "Pin Clipboard"/close-all to dismiss
    }

    @objc private func saveCopy() {
        guard let data = CaptureStore.pngData(panel.pinImage) else { return }
        Task {
            do {
                let url = try await Task.detached {
                    let url = CaptureStore.newURL(prefix: "Pinned", ext: "png", in: CaptureStore.screenshotFolder)
                    try data.write(to: url, options: .withoutOverwriting)
                    return url
                }.value
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch { NSApp.presentError(error) }
        }
    }
}
