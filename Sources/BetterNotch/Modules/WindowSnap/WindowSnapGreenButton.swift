import AppKit
@preconcurrency import ApplicationServices
import SwiftUI

@MainActor
final class WindowSnapGreenButton: ObservableObject {
    @AppStorage(prefKey("windowsnap", "maximize.greenButton")) var enabled = false {
        didSet {
            objectWillChange.send()
            if enabled { beginMonitoring() }
            else { stopMonitoring() }
        }
    }

    private struct Hit {
        let window: AXUIElement
        let frame: CGRect
        let pid: pid_t
    }

    private static let axQueue = DispatchQueue(label: "windowsnap.greenbutton", qos: .userInitiated)
    private weak var module: WindowSnapModule?
    private var timer: Timer?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var hit: Hit?
    private var pending = false
    private var swallowingClick = false
    private var generation = 0

    func start(module: WindowSnapModule) {
        self.module = module
        beginMonitoring()
    }

    private func beginMonitoring() {
        guard enabled, module != nil, timer == nil else { return }
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func stop() {
        stopMonitoring()
        module = nil
    }

    private func stopMonitoring() {
        timer?.invalidate()
        timer = nil
        removeTap()
    }

    private func removeTap() {
        generation &+= 1
        hit = nil
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        source = nil
        tap = nil
        swallowingClick = false
    }

    private func poll() {
        guard enabled, AXIsProcessTrusted() else {
            if tap != nil { removeTap() }
            return
        }
        installTap()
        guard let cursor = CGEvent(source: nil)?.location,
              let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier, pid != getpid() else {
            hit = nil
            return
        }
        if let hit, hit.pid != pid || !hit.frame.contains(cursor) { self.hit = nil }
        guard !pending else { return }
        pending = true
        let token = generation
        Self.axQueue.async { [weak self] in
            let hit = Self.lookup(at: cursor, pid: pid)
            DispatchQueue.main.async {
                guard let self else { return }
                self.pending = false
                guard self.generation == token, self.timer != nil, let current = CGEvent(source: nil)?.location else { return }
                self.hit = hit.flatMap { $0.frame.contains(current) ? $0 : nil }
            }
        }
    }

    private nonisolated static func lookup(at point: CGPoint, pid: pid_t) -> Hit? {
        guard let button = WSAX.element(at: point) else { return nil }
        var owner: pid_t = 0
        guard AXUIElementGetPid(button, &owner) == .success, owner == pid,
              let role = WSAX.attr(button, kAXSubroleAttribute) as? String,
              role == kAXFullScreenButtonSubrole as String || role == kAXZoomButtonSubrole as String,
              let frame = WSAX.frame(button), frame.width <= 40, frame.height <= 40,
              let window = WSAX.window(from: button),
              WSAX.attr(window, "AXFullScreen") as? Bool != true else { return nil }
        var positionWritable = DarwinBoolean(false)
        var sizeWritable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(window, kAXPositionAttribute as CFString, &positionWritable) == .success,
              AXUIElementIsAttributeSettable(window, kAXSizeAttribute as CFString, &sizeWritable) == .success,
              positionWritable.boolValue, sizeWritable.boolValue else { return nil }
        return Hit(window: window, frame: frame, pid: pid)
    }

    private func installTap() {
        guard tap == nil else { return }
        let mask: CGEventMask = (1 << CGEventType.leftMouseDown.rawValue) | (1 << CGEventType.leftMouseUp.rawValue)
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask,
            callback: { _, type, event, context in
                guard let context else { return Unmanaged.passUnretained(event) }
                let control = Unmanaged<WindowSnapGreenButton>.fromOpaque(context).takeUnretainedValue()
                return MainActor.assumeIsolated {
                    control.handle(type, event: event) ? nil : Unmanaged.passUnretained(event)
                }
            }, userInfo: Unmanaged.passUnretained(self).toOpaque()
        ), let runLoopSource = CFMachPortCreateRunLoopSource(nil, port, 0) else { return }
        tap = port
        source = runLoopSource
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
    }

    private func handle(_ type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            swallowingClick = false
            hit = nil
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        }
        if type == .leftMouseUp {
            let swallowed = swallowingClick
            swallowingClick = false
            return swallowed
        }
        guard type == .leftMouseDown, enabled,
              event.flags.intersection([.maskShift, .maskControl, .maskCommand, .maskAlternate]).isEmpty,
              let hit, hit.frame.contains(event.location),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == hit.pid else { return false }
        swallowingClick = true
        let token = generation
        DispatchQueue.main.async { [weak self] in
            guard let self, self.generation == token else { return }
            self.module?.manageWindow(.toggleMaximize, window: hit.window)
        }
        return true
    }
}
