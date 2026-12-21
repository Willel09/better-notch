import AppKit
import SwiftUI

final class NotchPanel: NSPanel {
    override var canBecomeKey: Bool { true }   // text fields inside modules (notes, translate) need key
    override var canBecomeMain: Bool { false }
}

@MainActor
final class NotchWindowController {
    let vm: NotchViewModel
    let panel: NotchPanel
    private var monitors: [Any] = []
    private var hoverWork: DispatchWorkItem?
    private var leaveWork: DispatchWorkItem?
    private var dragChangeCount = NSPasteboard(name: .drag).changeCount
    private var mouseIsDown = false

    static let canvas = CGSize(width: 900, height: 520)

    init(screen: NSScreen) {
        vm = NotchViewModel(screen: screen)
        panel = NotchPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
                           backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .init(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.isMovable = false
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true

        let host = NSHostingView(rootView: NotchRootView(vm: vm))
        host.sizingOptions = []
        panel.contentView = host
        layout()
        panel.orderFrontRegardless()
        installMonitors()

        observers.append(NotificationCenter.default.addObserver(forName: .notchOpenTab, object: nil, queue: .main) { [weak self] n in
            MainActor.assumeIsolated {
                guard let self, let id = n.object as? String, self.isPrimary, !self.hidden else { return }
                self.cancelPendingWork()
                self.vm.select(id)
                if self.vm.state != .expanded { self.vm.state = .collapsed; self.vm.expand() }
                self.vm.pinned = true
                self.panel.ignoresMouseEvents = false
            }
        })
        observers.append(NotificationCenter.default.addObserver(forName: .notchCollapse, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.cancelPendingWork(); self?.vm.collapse() }
        })
    }

    private var observers: [NSObjectProtocol] = []

    /// The controller that receives "open tab" requests (built-in screen if shown, else the first).
    static weak var primary: NotchWindowController?
    var isPrimary: Bool { Self.primary === self }

    private func cancelPendingWork() {
        hoverWork?.cancel(); hoverWork = nil
        leaveWork?.cancel(); leaveWork = nil
    }

    func layout() {
        let f = vm.screen.frame
        let c = Self.canvas
        panel.setFrame(CGRect(x: f.midX - c.width / 2, y: f.maxY - c.height, width: c.width, height: c.height), display: true)
    }

    private(set) var hidden = false

    func setHidden(_ h: Bool) {
        guard h != hidden else { return }
        hidden = h
        cancelPendingWork()
        if h { vm.collapse(); panel.ignoresMouseEvents = true }
        NSAnimationContext.runAnimationGroup { $0.duration = 0.2; panel.animator().alphaValue = h ? 0 : 1 }
    }

    func close() {
        cancelPendingWork()
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors.removeAll()
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        panel.orderOut(nil)
    }

    // MARK: mouse

    private func installMonitors() {
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .leftMouseDown, .leftMouseUp]
        if let g = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] e in
            MainActor.assumeIsolated { self?.handle(e) }
        }) { monitors.append(g) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] e in
            MainActor.assumeIsolated { self?.handle(e) }
            return e
        }) { monitors.append(l) }
    }

    private func handle(_ e: NSEvent) {
        let p = NSEvent.mouseLocation
        switch e.type {
        case .leftMouseDown:
            mouseIsDown = true
            dragChangeCount = NSPasteboard(name: .drag).changeCount
        case .leftMouseUp:
            mouseIsDown = false
            if vm.state == .dropping {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                    guard let self, self.vm.state == .dropping, !self.mouseIsDown, !self.vm.islandRect.contains(NSEvent.mouseLocation) else { return }
                    self.vm.collapse()
                }
            }
        case .leftMouseDragged:
            let draggingContent = NSPasteboard(name: .drag).changeCount != dragChangeCount
            if draggingContent, !hidden, vm.state != .overlay {
                let zone = CGRect(x: vm.screen.frame.midX - 260, y: vm.screen.frame.maxY - 110, width: 520, height: 111)
                if zone.contains(p) { vm.beginDrop() }
            }
        default: break
        }
        track(p)
    }

    private func track(_ p: CGPoint) {
        if hidden { return }
        let inside = vm.islandRect.contains(p)
        panel.ignoresMouseEvents = !inside
        vm.hovering = inside

        switch vm.state {
        case .collapsed:
            leaveWork?.cancel()
            if inside, AppSettings.shared.openTrigger == .hover, !mouseIsDown {
                if hoverWork == nil {
                    let w = DispatchWorkItem { [weak self] in
                        guard let self else { return }
                        self.hoverWork = nil
                        if !self.hidden, self.vm.state == .collapsed, self.vm.islandRect.contains(NSEvent.mouseLocation) { self.vm.expand(); self.panel.ignoresMouseEvents = false }
                    }
                    hoverWork = w
                    DispatchQueue.main.asyncAfter(deadline: .now() + AppSettings.shared.hoverDelay, execute: w)
                }
            } else {
                hoverWork?.cancel(); hoverWork = nil
            }
        case .expanded, .dropping:
            hoverWork?.cancel(); hoverWork = nil
            if inside || vm.pinned || (vm.state == .dropping && mouseIsDown) {
                leaveWork?.cancel(); leaveWork = nil
            } else if leaveWork == nil {
                let w = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.leaveWork = nil
                    if !self.vm.pinned, !self.vm.islandRect.contains(NSEvent.mouseLocation), !self.modalUIActive { self.vm.collapse(); self.panel.ignoresMouseEvents = true }
                }
                leaveWork = w
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: w)
            }
        case .overlay:
            break
        }
    }

    /// Don't collapse while a menu/popover/sheet that belongs to the notch is open.
    private var modalUIActive: Bool {
        NSApp.windows.contains { $0.isVisible && $0 !== panel && ($0.level.rawValue >= panel.level.rawValue || $0.className.contains("Popover") || $0.className.contains("Menu")) && $0.parent === panel }
    }
}
