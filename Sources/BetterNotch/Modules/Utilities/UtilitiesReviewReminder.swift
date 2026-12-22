import SwiftUI
import UserNotifications

enum UtilitiesReviewFrequency: Int, CaseIterable {
    case off = 0, weekly = 7, monthly = 30

    var title: String {
        switch self {
        case .off: "Off"
        case .weekly: "Every 7 Days"
        case .monthly: "Every 30 Days"
        }
    }

    var interval: TimeInterval { Double(rawValue) * 86_400 }
}

@MainActor
final class UtilitiesReviewReminder: ObservableObject {
    @AppStorage(prefKey("utilities", "cleaner.reviewReminder")) private var savedFrequency = UtilitiesReviewFrequency.off
    @Published private(set) var status = ""
    private let identifier = "utilities.cleaner.review"
    private var active = false
    private var allowPrompt = false
    private var revision = 0
    private var update: Task<Void, Never>?

    var frequency: UtilitiesReviewFrequency { savedFrequency }

    func start() {
        active = true
        reconcile()
    }

    func stop() {
        active = false
        allowPrompt = false
        clearScheduled()
        reconcile()
    }

    func setFrequency(_ frequency: UtilitiesReviewFrequency) {
        guard active else { return }
        savedFrequency = frequency
        objectWillChange.send()
        allowPrompt = frequency != .off
        if frequency == .off { clearScheduled() }
        reconcile()
    }

    private func reconcile() {
        revision += 1
        guard update == nil else { return }
        update = Task { [weak self] in
            guard let self else { return }
            var applied: Int
            repeat {
                applied = revision
                let prompt = allowPrompt
                allowPrompt = false
                await applySchedule(revision: applied, permissionPrompt: prompt)
            } while revision != applied
            update = nil
        }
    }

    private func applySchedule(revision token: Int, permissionPrompt: Bool) async {
        let frequency = savedFrequency
        guard active, frequency != .off else {
            clearScheduled()
            status = ""
            return
        }
        guard Bundle.main.bundleIdentifier != nil else {
            status = "Review reminders are available in the packaged Better Notch app."
            return
        }
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard token == revision else { return }
        var granted = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
        if settings.authorizationStatus == .notDetermined, permissionPrompt {
            granted = (try? await center.requestAuthorization(options: [.alert])) ?? false
        }
        guard token == revision else { return }
        guard granted else {
            center.removePendingNotificationRequests(withIdentifiers: [identifier])
            status = "Allow Better Notch notifications in System Settings to receive reminders."
            return
        }

        let pending = await center.pendingNotificationRequests()
        guard token == revision else { return }
        if let trigger = pending.first(where: { $0.identifier == identifier })?.trigger as? UNTimeIntervalNotificationTrigger,
           trigger.timeInterval == frequency.interval, trigger.repeats {
            showNext(for: trigger)
            return
        }
        let content = UNMutableNotificationContent()
        content.title = "Cleaner review reminder"
        content.body = "Open Cleaner in Better Notch to review caches and messaging downloads."
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: frequency.interval, repeats: true)
        do {
            try await center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: trigger))
            if token == revision { showNext(for: trigger) }
        } catch {
            if token == revision { status = "The reminder could not be scheduled. \(error.localizedDescription)" }
        }
    }

    private func showNext(for trigger: UNTimeIntervalNotificationTrigger) {
        status = trigger.nextTriggerDate().map { "Next reminder: \($0.bnFormatted(date: .abbreviated, time: .shortened))." }
            ?? "Cleaner review reminder scheduled."
    }

    private func clearScheduled() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
    }
}

struct UtilitiesReviewReminderPicker: View {
    @ObservedObject var reminder: UtilitiesReviewReminder

    var body: some View {
        Picker("Review Reminder", selection: Binding(get: { reminder.frequency }, set: reminder.setFrequency)) {
            ForEach(UtilitiesReviewFrequency.allCases, id: \.self) { frequency in
                Text(frequency.title).tag(frequency)
            }
        }
        .notchHelp(reminder.status.isEmpty ? "Schedule a notification to review Cleaner." : reminder.status)
        .accessibilityHint(reminder.status)
    }
}

struct UtilitiesReviewReminderStatus: View {
    @ObservedObject var reminder: UtilitiesReviewReminder

    var body: some View {
        if !reminder.status.isEmpty {
            Text(reminder.status).foregroundStyle(.secondary)
        }
    }
}
