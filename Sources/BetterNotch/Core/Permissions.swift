import AppKit
import ApplicationServices
import EventKit
import CoreLocation
import AVFoundation

@MainActor
enum Permissions {
    static func title(_ k: PermissionKind) -> String {
        switch k {
        case .accessibility: "Accessibility"
        case .calendars: "Calendars"
        case .reminders: "Reminders"
        case .automation: "Automation"
        case .screenRecording: "Screen Recording"
        case .fullDiskAccess: "Full Disk Access"
        case .location: "Location"
        case .camera: "Camera"
        case .bluetooth: "Bluetooth"
        }
    }

    static func explanation(_ k: PermissionKind) -> String {
        switch k {
        case .accessibility: "Lets Better Notch move and snap windows, read global shortcuts and paste for you."
        case .calendars: "Lets Better Notch show upcoming events. Nothing leaves your Mac."
        case .reminders: "Lets Better Notch show and sync reminders and tasks."
        case .automation: "Lets Better Notch control Music, Spotify, Finder and System Events."
        case .screenRecording: "Lets Better Notch show live window previews and capture the screen."
        case .fullDiskAccess: "Lets Better Notch clean caches and find app leftovers anywhere."
        case .location: "Lets Better Notch show the weather where you are. Optional, you can type a city."
        case .camera: "Lets Better Notch show a camera mirror before calls."
        case .bluetooth: "Lets Better Notch show battery levels of connected devices."
        }
    }

    static func isGranted(_ k: PermissionKind) -> Bool {
        switch k {
        case .accessibility: return AXIsProcessTrusted()
        case .calendars: return EKEventStore.authorizationStatus(for: .event) == .fullAccess
        case .reminders: return EKEventStore.authorizationStatus(for: .reminder) == .fullAccess
        case .screenRecording: return CGPreflightScreenCaptureAccess()
        case .location:
            let s = CLLocationManager().authorizationStatus
            return s == .authorizedAlways || s == .authorized
        case .camera: return AVCaptureDevice.authorizationStatus(for: .video) == .authorized
        case .fullDiskAccess:
            let p = NSHomeDirectory() + "/Library/Safari/Bookmarks.plist"
            return FileManager.default.isReadableFile(atPath: p)
        case .automation, .bluetooth: return true // prompted on first use
        }
    }

    static let eventStore = EKEventStore()

    static func request(_ k: PermissionKind) {
        switch k {
        case .accessibility:
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
            openPane("Privacy_Accessibility")
        case .calendars:
            eventStore.requestFullAccessToEvents { _, _ in }
        case .reminders:
            eventStore.requestFullAccessToReminders { _, _ in }
        case .screenRecording:
            _ = CGRequestScreenCaptureAccess()
            openPane("Privacy_ScreenCapture")
        case .fullDiskAccess: openPane("Privacy_AllFiles")
        case .automation: openPane("Privacy_Automation")
        case .location: openPane("Privacy_LocationServices")
        case .camera: AVCaptureDevice.requestAccess(for: .video) { _ in }
        case .bluetooth: openPane("Privacy_Bluetooth")
        }
    }

    static func openPane(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Permissions needed by installed modules.
    static func needed() -> [PermissionKind: [String]] {
        var r: [PermissionKind: [String]] = [:]
        for m in ModuleRegistry.shared.enabled { for p in m.permissions { r[p, default: []].append(m.title) } }
        return r
    }
}
