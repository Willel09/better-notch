import EventKit
import SwiftUI

/// Authorization helpers shared by Calendar, Today and Tasks (macOS 14: fullAccess / writeOnly / denied).
enum EventKitAccess {
    enum State { case granted, notDetermined, denied, writeOnly, restricted }

    static func state(_ type: EKEntityType) -> State {
        switch EKEventStore.authorizationStatus(for: type) {
        case .fullAccess: return .granted
        case .notDetermined: return .notDetermined
        case .writeOnly: return .writeOnly
        case .restricted: return .restricted
        default: return .denied
        }
    }

    @MainActor
    static func request(_ type: EKEntityType, completion: @escaping @MainActor () -> Void) {
        let done: @Sendable (Bool, Error?) -> Void = { _, _ in Task { @MainActor in completion() } }
        if type == .event {
            Permissions.eventStore.requestFullAccessToEvents(completion: done)
        } else {
            Permissions.eventStore.requestFullAccessToReminders(completion: done)
        }
    }

    @MainActor
    static func openSettings(_ type: EKEntityType) {
        Permissions.openPane(type == .event ? "Privacy_Calendars" : "Privacy_Reminders")
    }
}

/// Permission placeholder that explains the exact authorization state and offers the right action:
/// the system prompt when undecided, System Settings when the user already said no (the prompt
/// never shows twice) or only granted write-only access (which cannot read events).
struct EventKitAccessView: View {
    let type: EKEntityType
    var compact = false
    var onChange: @MainActor () -> Void = {}
    @State private var refresh = 0

    private var noun: String { type == .event ? "Calendar" : "Reminders" }

    var body: some View {
        let _ = refresh
        let state = EventKitAccess.state(type)
        let message: String = {
            switch state {
            case .writeOnly: return "Only write access was granted, so \(noun) can’t be read. Allow full access in System Settings."
            case .denied: return "\(noun) access was turned off. Turn it on in System Settings → Privacy & Security."
            case .restricted: return "\(noun) access is restricted on this Mac (for example by a device policy)."
            default: return type == .event ? "Lets Better Notch show upcoming events. Nothing leaves your Mac."
                                           : "Lets Better Notch show and sync reminders and tasks."
            }
        }()
        let layout = compact ? AnyLayout(HStackLayout(spacing: 10)) : AnyLayout(VStackLayout(spacing: 8))
        layout {
            if !compact { Image(systemName: "lock.shield").font(.system(size: 22)).foregroundStyle(Theme.accent) }
            VStack(spacing: 4) {
                Text("\(noun) access needed").font(.system(size: 12, weight: .semibold))
                Text(message).font(.system(size: 11)).foregroundStyle(Theme.secondary)
                    .multilineTextAlignment(compact ? .leading : .center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if state == .notDetermined {
                Button("Grant access") {
                    EventKitAccess.request(type) { refresh += 1; onChange() }
                }
                .buttonStyle(.borderedProminent).controlSize(.small)
            } else if state != .restricted {
                Button("Open System Settings") { EventKitAccess.openSettings(type) }
                    .buttonStyle(.borderedProminent).controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: compact ? nil : .infinity)
    }
}
