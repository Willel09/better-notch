import AppKit
import Carbon.HIToolbox
import Combine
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
    private var observers: [NSObjectProtocol] = []
    private var bag = Set<AnyCancellable>()
    private var hoverWork: DispatchWorkItem?
    private var leaveWork: DispatchWorkItem?
    private var dragChangeCount = NSPasteboard(name: .drag).changeCount
    private var mouseIsDown = false
    /// A menu opened from inside the open notch (tab overflow, module menus) is being tracked.
    private var notchMenuOpen = false
    private(set) var hidden = false
    private var closed = false

    static let canvas = CGSize(width: 1100, height: 540)

    /// All live controllers (one per screen that shows a notch). Set by the app delegate.
    static var all: [NotchWindowController] = []
    /// The controller that receives "open tab" requests (built-in screen if shown, else the first).
    static weak var primary: NotchWindowController?

    /// Where programmatic opens go: the primary notch, unless it is hidden by a fullscreen app;
    /// then the visible notch under the pointer, then any visible notch.
    static var openTarget: NotchWindowController? {
        if let p = primary, !p.hidden { return p }
        let visible = all.filter { !$0.hidden }
        let mouse = NSEvent.mouseLocation
        return visible.first { $0.vm.screen.frame.contains(mouse) } ?? visible.first
    }
    var isPrimary: Bool { Self.primary === self }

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
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.setAccessibilityLabel("Better Notch")

        let host = NSHostingView(rootView: NotchRootView(vm: vm))
        host.sizingOptions = []
        panel.contentView = host
        layout()
        panel.orderFrontRegardless()
        installMonitors()
        installObservers()
    }

    private func installObservers() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: .notchOpenTab, object: nil, queue: .main) { [weak self] n in
            MainActor.assumeIsolated {
                guard let self, let id = n.object as? String, Self.openTarget === self else { return }
                self.openProgrammatically(tab: id, explicit: true)
            }
        })
        observers.append(nc.addObserver(forName: .notchToggle, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, Self.openTarget === self else { return }
                if self.vm.state == .expanded || self.vm.state == .dropping {
                    self.cancelPendingWork(); self.vm.collapse()
                } else {
                    self.openProgrammatically(tab: AppSettings.shared.lastTab, explicit: false)
                }
            }
        })
        observers.append(nc.addObserver(forName: .notchCollapse, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.cancelPendingWork(); self?.vm.collapse() }
        })
        observers.append(nc.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.vm.state != .collapsed else { return }
                if self.vm.contains(NSEvent.mouseLocation) { self.notchMenuOpen = true }
            }
        })
        observers.append(nc.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.notchMenuOpen else { return }
                self.notchMenuOpen = false
                self.track(NSEvent.mouseLocation)
            }
        })
        // Once collapsed, hand keyboard focus back to the app the user was in.
        vm.$state.removeDuplicates().sink { [weak self] state in
            guard state == .collapsed else { return }
            DispatchQueue.main.async { self?.didCollapse() }
        }.store(in: &bag)
    }

    private func openProgrammatically(tab id: String, explicit: Bool) {
        cancelPendingWork()
        vm.select(id)
        if vm.state == .overlay { return }
        if vm.state != .expanded { vm.state = .collapsed; vm.expand(keepSelection: explicit) }
        vm.holdOpenUntilVisited = true
        updateMouseIgnoring(NSEvent.mouseLocation)
    }

    private func cancelPendingWork() {
        hoverWork?.cancel(); hoverWork = nil
        leaveWork?.cancel(); leaveWork = nil
    }

    func layout() {
        let f = vm.screen.frame
        let c = Self.canvas
        panel.setFrame(CGRect(x: f.midX - c.width / 2, y: f.maxY - c.height, width: c.width, height: c.height), display: true)
    }

    func setHidden(_ h: Bool) {
        guard h != hidden, !closed else { return }
        hidden = h
        cancelPendingWork()
        if h { vm.collapse(); setIgnoresMouse(true); setHovering(false); vm.stripHover = false }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.2
            panel.animator().alphaValue = h ? 0 : 1
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        cancelPendingWork()
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors.removeAll()
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        bag.removeAll()
        panel.orderOut(nil)
        panel.contentView = nil
    }

    // MARK: state helpers (only touch published/AppKit state on change: mouse moves arrive constantly)

    private func setIgnoresMouse(_ v: Bool) { if panel.ignoresMouseEvents != v { panel.ignoresMouseEvents = v } }
    private func setHovering(_ v: Bool) { if vm.hovering != v { vm.hovering = v } }
    /// A transparent collapsed island (no-notch display) never takes mouse events: the menu bar stays usable.
    private func updateMouseIgnoring(_ p: CGPoint) { setIgnoresMouse(hidden || vm.collapsedInvisible || !vm.contains(p)) }

    private func didCollapse() {
        guard !closed, vm.state == .collapsed else { return }
        updateMouseIgnoring(NSEvent.mouseLocation)
        // A nonactivating panel keeps keyboard focus after its text field was used; give it back.
        guard panel.isKeyWindow else { return }
        let delay = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.05 : 0.4
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.closed, self.vm.state == .collapsed, self.panel.isKeyWindow else { return }
            self.panel.makeFirstResponder(nil)
            self.panel.orderOut(nil)
            self.panel.orderFrontRegardless()
        }
    }

    /// The user is typing into a field inside the notch.
    private var isEditingText: Bool {
        guard panel.isKeyWindow, let tv = panel.firstResponder as? NSTextView else { return false }
        return tv.isEditable
    }

    // MARK: input

    private func installMonitors() {
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .leftMouseDown, .leftMouseUp, .rightMouseDown]
        if let g = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] e in
            MainActor.assumeIsolated { self?.handle(e, local: false) }
        }) { monitors.append(g) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] e in
            MainActor.assumeIsolated { self?.handle(e, local: true) }
            return e
        }) { monitors.append(l) }
        if let g = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel, handler: { [weak self] e in
            MainActor.assumeIsolated { self?.handleScroll(e) }
        }) { monitors.append(g) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel, handler: { [weak self] e in
            MainActor.assumeIsolated { self?.handleScroll(e) }
            return e
        }) { monitors.append(l) }
        if let k = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] e in
            let consumed = MainActor.assumeIsolated { self?.consumesKey(e) ?? false }
            return consumed ? nil : e
        }) { monitors.append(k) }
    }

    /// Esc closes the open notch, ⌃⇥ / ⌃⇧⇥ switch tabs. Returns true when the key was handled.
    private func consumesKey(_ e: NSEvent) -> Bool {
        guard e.window === panel, vm.state == .expanded else { return false }
        if (panel.firstResponder as? NSTextView)?.hasMarkedText() == true { return false } // IME composition
        let mods = e.modifierFlags.intersection([.command, .option, .control, .shift])
        switch Int(e.keyCode) {
        case kVK_Escape where mods.isEmpty:
            cancelPendingWork()
            vm.collapse()
            return true
        case kVK_Tab where mods == [.control]:
            vm.selectAdjacent(1); return true
        case kVK_Tab where mods == [.control, .shift]:
            vm.selectAdjacent(-1); return true
        default:
            return false
        }
    }

    private func handle(_ e: NSEvent, local: Bool) {
        guard !closed else { return }
        let p = NSEvent.mouseLocation
        switch e.type {
        case .leftMouseDown, .rightMouseDown:
            if e.type == .leftMouseDown {
                mouseIsDown = true
                dragChangeCount = NSPasteboard(name: .drag).changeCount
            }
            let inside = vm.contains(p)
            if inside, local, e.window === panel, vm.state == .collapsed, !hidden, e.type == .leftMouseDown, !vm.isInStripControls(p) {
                cancelPendingWork()
                vm.expand()
            } else if inside, !local, vm.collapsedInvisible, AppSettings.shared.noNotchClickOpen, !hidden, e.type == .leftMouseDown {
                // Notch-less display, "click to open": the click also reaches the menu bar beneath.
                cancelPendingWork()
                vm.expand()
                vm.holdOpenUntilVisited = true
            } else if !inside, vm.state == .expanded, !vm.pinned, !belongsToNotch(e.window), !modalUIActive {
                // Click outside closes the notch.
                cancelPendingWork()
                vm.collapse()
            }
        case .leftMouseUp:
            mouseIsDown = false
            if vm.state == .dropping {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                    guard let self, self.vm.state == .dropping, !self.mouseIsDown, !self.vm.contains(NSEvent.mouseLocation) else { return }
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

    // MARK: swipe (displays without a notch)

    /// Finger travel (pt) accumulated in the current trackpad gesture; + = fingers moving down.
    private var swipeAccum: CGFloat = 0
    private var swipeArmed = false
    static let swipeThreshold: CGFloat = 25

    /// Two-finger swipe down at the top centre opens; swipe up in the panel's top area closes.
    private func handleScroll(_ e: NSEvent) {
        guard !closed, !hidden, !vm.hasPhysicalNotch, e.hasPreciseScrollingDeltas else { return }
        if e.momentumPhase != [] { return }
        let p = NSEvent.mouseLocation
        if e.phase.contains(.began) || e.phase.contains(.mayBegin) {
            swipeAccum = 0
            swipeArmed = zoneAllowsSwipe(p)
        }
        guard swipeArmed else {
            if e.phase.contains(.ended) || e.phase.contains(.cancelled) { swipeAccum = 0 }
            return
        }
        // scrollingDeltaY follows the content; with natural scrolling that equals the finger direction.
        let fingerDown = e.isDirectionInvertedFromDevice ? e.scrollingDeltaY : -e.scrollingDeltaY
        swipeAccum += fingerDown
        if vm.state == .collapsed, swipeAccum >= Self.swipeThreshold {
            swipeArmed = false
            cancelPendingWork()
            vm.expand()
            vm.holdOpenUntilVisited = true
            updateMouseIgnoring(p)
        } else if vm.state == .expanded, swipeAccum <= -Self.swipeThreshold {
            swipeArmed = false
            cancelPendingWork()
            vm.collapse()
        }
        if e.phase.contains(.ended) || e.phase.contains(.cancelled) { swipeAccum = 0; swipeArmed = false }
    }

    private func zoneAllowsSwipe(_ p: CGPoint) -> Bool {
        switch vm.state {
        case .collapsed:
            return vm.triggerRect.contains(p)
        case .expanded:
            // Top band of the open panel (header row), so scroll views inside modules keep working.
            let r = vm.islandRect
            return r.contains(p) && p.y >= r.maxY - vm.notchSize.height - 30
        default:
            return false
        }
    }

    /// Windows that are part of the notch UI (the panel itself, its popovers/sheets).
    private func belongsToNotch(_ w: NSWindow?) -> Bool {
        guard let w else { return false }
        if w === panel { return true }
        var parent = w.parent
        while let p = parent { if p === panel { return true }; parent = p.parent }
        return w is NotchPanel // module-owned floating notch panels
    }

    private func track(_ p: CGPoint) {
        if hidden { return }
        let inside = vm.contains(p)
        setIgnoresMouse(!inside || vm.collapsedInvisible)
        setHovering(inside)
        let onControls = inside && vm.isInStripControls(p)
        if vm.stripHover != onControls { vm.stripHover = onControls }

        switch vm.state {
        case .collapsed:
            leaveWork?.cancel(); leaveWork = nil
            // Resting on inline live-activity controls never opens the notch; the rest of the strip does.
            let hoverOpens = vm.hasPhysicalNotch ? AppSettings.shared.openTrigger == .hover : AppSettings.shared.noNotchHoverOpen
            if inside, !onControls, hoverOpens, !mouseIsDown {
                if hoverWork == nil {
                    let w = DispatchWorkItem { [weak self] in
                        guard let self else { return }
                        self.hoverWork = nil
                        let now = NSEvent.mouseLocation
                        if !self.hidden, self.vm.state == .collapsed, self.vm.contains(now), !self.vm.isInStripControls(now) {
                            self.vm.expand()
                            self.updateMouseIgnoring(NSEvent.mouseLocation)
                        }
                    }
                    hoverWork = w
                    DispatchQueue.main.asyncAfter(deadline: .now() + max(0, AppSettings.shared.hoverDelay), execute: w)
                }
            } else {
                hoverWork?.cancel(); hoverWork = nil
            }
        case .expanded, .dropping:
            hoverWork?.cancel(); hoverWork = nil
            if inside { vm.holdOpenUntilVisited = false }
            if inside || vm.pinned || (vm.state == .expanded && AppSettings.shared.stayOpen) || vm.holdOpenUntilVisited || (vm.state == .dropping && mouseIsDown) {
                leaveWork?.cancel(); leaveWork = nil
            } else if leaveWork == nil {
                let w = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.leaveWork = nil
                    guard !self.vm.pinned, !(self.vm.state == .expanded && AppSettings.shared.stayOpen), !self.vm.holdOpenUntilVisited, !self.vm.contains(NSEvent.mouseLocation),
                          !self.modalUIActive, !(self.vm.state == .expanded && self.isEditingText) else { return }
                    self.vm.collapse()
                    self.setIgnoresMouse(true)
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
        if notchMenuOpen { return true }
        if panel.attachedSheet != nil { return true }
        return NSApp.windows.contains { $0.isVisible && $0 !== panel && belongsToNotch($0) && !($0 is NotchPanel) }
    }
}
