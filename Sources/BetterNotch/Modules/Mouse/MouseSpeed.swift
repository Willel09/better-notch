import Foundation
import IOKit

/// Temporary mouse tracking-speed override through the HID parameter interface
/// (IOHIDGet/SetAccelerationWithKey on the NXEventHandle). These calls are public but deprecated,
/// so they are resolved at runtime. The value is only held by the HID driver for this login session:
/// nothing is written to the user's preferences, and the original value is restored on stop.
/// The original is also remembered in our own defaults so a crash is repaired at the next launch.
@MainActor
enum MouseSpeed {
    private typealias OpenFn = @convention(c) () -> mach_port_t
    private typealias CloseFn = @convention(c) (mach_port_t) -> Void
    private typealias GetFn = @convention(c) (mach_port_t, CFString, UnsafeMutablePointer<Double>) -> kern_return_t
    private typealias SetFn = @convention(c) (mach_port_t, CFString, Double) -> kern_return_t

    private static let key = "HIDMouseAcceleration" as CFString // kIOHIDMouseAccelerationType
    private static let originalKey = prefKey("mouse", "speedOriginal")

    private static let handle = dlopen(nil, RTLD_NOW)
    private static func sym<T>(_ name: String, _: T.Type) -> T? {
        guard let p = dlsym(handle, name) else { return nil }
        return unsafeBitCast(p, to: T.self)
    }

    private(set) static var lastError: String?

    private static func withConnection<R>(_ body: (mach_port_t) -> R?) -> R? {
        guard let open = sym("NXOpenEventStatus", OpenFn.self),
              let close = sym("NXCloseEventStatus", CloseFn.self) else {
            lastError = "This macOS version does not offer the HID speed interface."
            return nil
        }
        let h = open()
        guard h != 0 else { lastError = "macOS refused access to the pointer settings."; return nil }
        defer { close(h) }
        return body(h)
    }

    static func current() -> Double? {
        guard let get = sym("IOHIDGetAccelerationWithKey", GetFn.self) else { return nil }
        return withConnection { h in
            var v = 0.0
            return get(h, key, &v) == KERN_SUCCESS ? v : nil
        }
    }

    @discardableResult
    private static func set(_ value: Double) -> Bool {
        guard let setFn = sym("IOHIDSetAccelerationWithKey", SetFn.self) else {
            lastError = "This macOS version does not offer the HID speed interface."
            return false
        }
        let ok = withConnection { h in setFn(h, key, value) == KERN_SUCCESS } ?? false
        if !ok && lastError == nil { lastError = "macOS did not accept the new speed." }
        return ok
    }

    /// Applies `value` (system scale, 0 = slowest … 3 = fastest) and remembers the original once.
    static func apply(_ value: Double) {
        lastError = nil
        let d = UserDefaults.standard
        if d.object(forKey: originalKey) == nil {
            guard let original = current() else {
                if lastError == nil { lastError = "Could not read the current pointer speed." }
                return
            }
            d.set(original, forKey: originalKey)
        }
        if let now = current(), abs(now - value) < 0.0001 { return }
        set(value)
    }

    /// Puts the user's own speed back, if we changed it.
    static func restore() {
        let d = UserDefaults.standard
        guard let original = d.object(forKey: originalKey) as? Double else { return }
        if set(original) { d.removeObject(forKey: originalKey) }
    }
}
