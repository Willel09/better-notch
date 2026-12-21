import AppKit
import ApplicationServices
import EventKit
import CoreLocation
import AVFoundation
import CoreBluetooth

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
        case .bluetooth:
            // Not yet asked counts as fine: macOS prompts the first time a feature uses Bluetooth.
            let a = CBManager.authorization
            return a == .allowedAlways || a == .notDetermined
        case .automation: return true // per target app, prompted on first use
        }
    }

    /// The user explicitly said no (so a prompt will not appear again; only System Settings helps).
    static func isDenied(_ k: PermissionKind) -> Bool {
        switch k {
        case .calendars: let s = EKEventStore.authorizationStatus(for: .event); return s == .denied || s == .restricted
        case .reminders: let s = EKEventStore.authorizationStatus(for: .reminder); return s == .denied || s == .restricted
        case .camera: let s = AVCaptureDevice.authorizationStatus(for: .video); return s == .denied || s == .restricted
        case .location: let s = CLLocationManager().authorizationStatus; return s == .denied || s == .restricted
        case .bluetooth: let a = CBManager.authorization; return a == .denied || a == .restricted
        default: return false
        }
    }

    /// System Settings privacy pane anchor for a permission.
    static func paneAnchor(_ k: PermissionKind) -> String {
        switch k {
        case .accessibility: "Privacy_Accessibility"
        case .calendars: "Privacy_Calendars"
        case .reminders: "Privacy_Reminders"
        case .automation: "Privacy_Automation"
        case .screenRecording: "Privacy_ScreenCapture"
        case .fullDiskAccess: "Privacy_AllFiles"
        case .location: "Privacy_LocationServices"
        case .camera: "Privacy_Camera"
        case .bluetooth: "Privacy_Bluetooth"
        }
    }

    /// Opens the matching pane in System Settings (to grant after a denial, or to revoke).
    static func openSettings(_ k: PermissionKind) { openPane(paneAnchor(k)) }

    static let eventStore = EKEventStore()

    static func request(_ k: PermissionKind) {
        // After a denial macOS never prompts again; send the user straight to the right pane.
        if isDenied(k) { openSettings(k); return }
        switch k {
        case .accessibility:
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
            openPane("Privacy_Accessibility")
        case .calendars:
            eventStore.requestFullAccessToEvents { _, _ in Task { @MainActor in NotificationCenter.default.post(name: .permissionsChanged, object: nil) } }
        case .reminders:
            eventStore.requestFullAccessToReminders { _, _ in Task { @MainActor in NotificationCenter.default.post(name: .permissionsChanged, object: nil) } }
        case .screenRecording:
            _ = CGRequestScreenCaptureAccess()
            openPane("Privacy_ScreenCapture")
        case .fullDiskAccess: openPane("Privacy_AllFiles")
        case .automation: openPane("Privacy_Automation")
        case .location: openPane("Privacy_LocationServices")
        case .camera: AVCaptureDevice.requestAccess(for: .video) { _ in Task { @MainActor in NotificationCenter.default.post(name: .permissionsChanged, object: nil) } }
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

extension Notification.Name {
    /// Posted after an in-app permission prompt finishes (Settings/onboarding refresh on it).
    static let permissionsChanged = Notification.Name("bn.permissionsChanged")
}
