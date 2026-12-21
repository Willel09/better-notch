import EventKit
import SwiftUI

private struct TodayEntry: Identifiable, Sendable {
    enum Kind: Sendable { case event, reminder, bedtime, now }

    let id: String
    let title: String
    let date: Date
    let allDay: Bool
    let kind: Kind
    var end: Date? = nil
    var completed = false
    var busy = false

    var symbol: String {
        switch kind {
        case .event: "calendar"
        case .reminder: completed ? "checkmark.circle.fill" : "list.bullet.circle"
        case .bedtime: "moon.stars"
        case .now: "circle.fill"
        }
    }

    func isPast(at now: Date) -> Bool {
        completed || (!allDay && (end ?? date) < now)
    }
}

@MainActor
final class TodayModule: NotchModule, ObservableObject {
    let id = "today"
    let title = "Today"
    let symbol = "sun.horizon.fill"
    let category = ModuleCategory.productivity
    let summary = "Events, reminders and tasks on one timeline for today."
    let hasNotchTab = true
    let preferredHeight: CGFloat = 226
    var permissions: [PermissionKind] { showReminders ? [.calendars, .reminders] : [.calendars] }

    @AppStorage(prefKey("today", "showReminders")) fileprivate var showReminders = false {
        didSet { refresh() }
    }
    @AppStorage(prefKey("today", "showBedtime")) fileprivate var showBedtime = true {
        didSet { objectWillChange.send() }
    }
    @AppStorage(prefKey("today", "bedtimeHour")) private var bedtimeHour = 23
    @AppStorage(prefKey("today", "bedtimeMinute")) private var bedtimeMinute = 0

    @Published fileprivate private(set) var now = Date()
    @Published fileprivate private(set) var hasCalendarAccess = false
    @Published fileprivate private(set) var hasReminderAccess = false
    @Published fileprivate private(set) var events: [TodayEntry] = []
    @Published fileprivate private(set) var reminders: [TodayEntry] = []
    private var day: DateInterval?
    private var timer: Timer?
    private var observer: NSObjectProtocol?
    private var eventFetch: Task<Void, Never>?
    private var reminderFetch: Any?
    private var generation = 0

    /// Tasks module items due today (skips ones already shown as reminders).
    fileprivate var tasks: [TodayEntry] {
        guard let t = ModuleRegistry.shared.module("tasks") as? TasksModule, ModuleRegistry.shared.isEnabled("tasks") else { return [] }
        let cal = Calendar.current
        let reminderIDs = Set(reminders.map(\.id))
        return t.publicTasks.compactMap { task in
            guard let due = task.due, cal.isDate(due, inSameDayAs: now), !reminderIDs.contains("reminder:\(task.id)") else { return nil }
            let comps = cal.dateComponents([.hour, .minute], from: due)
            return TodayEntry(id: "task:\(task.id)", title: task.title, date: due, allDay: comps.hour == 0 && comps.minute == 0,
                              kind: .reminder, completed: task.completed)
        }
    }

    fileprivate var timeline: [TodayEntry] {
        var entries = events + reminders + tasks
        let marker = TodayEntry(id: "now", title: "Now", date: now, allDay: false, kind: .now)
        entries.append(marker)
        if showBedtime {
            entries.append(TodayEntry(id: "bedtime", title: "Bedtime", date: bedtime, allDay: false, kind: .bedtime))
        }
        return ordered(entries)
    }

    fileprivate var upcoming: [TodayEntry] {
        Array(ordered((events + reminders + tasks).filter { !$0.isPast(at: now) }).prefix(2))
    }

    fileprivate var freeTime: String {
        guard hasCalendarAccess else { return "Calendar access needed" }
        let timed = events.filter { !$0.allDay && $0.busy }
        if timed.contains(where: { $0.date <= now && ($0.end ?? $0.date) > now }) {
            return "Event in progress"
        }
        guard let next = timed.map(\.date).filter({ $0 > now }).min() else {
            return "No more events today"
        }
        let minutes = Int(ceil(next.timeIntervalSince(now) / 60))
        let duration = Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
        return "\(duration) free"
    }

    fileprivate var bedtime: Date {
        get {
            Calendar.autoupdatingCurrent.date(bySettingHour: bedtimeHour, minute: bedtimeMinute, second: 0, of: now) ?? now
        }
        set {
            objectWillChange.send()
            let components = Calendar.autoupdatingCurrent.dateComponents([.hour, .minute], from: newValue)
            bedtimeHour = components.hour ?? 23
            bedtimeMinute = components.minute ?? 0
        }
    }

    func start() {
        guard timer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        refresh()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        cancelFetches()
        day = nil
        events = []
        reminders = []
    }

    fileprivate func request(_ kind: PermissionKind) {
        let completion: @Sendable (Bool, Error?) -> Void = { [weak self] _, _ in
            Task { @MainActor in self?.refresh() }
        }
        switch kind {
        case .calendars: Permissions.eventStore.requestFullAccessToEvents(completion: completion)
        case .reminders: Permissions.eventStore.requestFullAccessToReminders(completion: completion)
        default: break
        }
    }

    private func ordered(_ entries: [TodayEntry]) -> [TodayEntry] {
        entries.sorted {
            if $0.allDay != $1.allDay { return $0.allDay }
            return ($0.date, $0.title, $0.id) < ($1.date, $1.title, $1.id)
        }
    }

    private func cancelFetches() {
        generation += 1
        eventFetch?.cancel()
        eventFetch = nil
        if let reminderFetch { Permissions.eventStore.cancelFetchRequest(reminderFetch) }
        reminderFetch = nil
    }

    private func refresh() {
        guard timer != nil else { return }
        cancelFetches()
        now = Date()
        let calendar = Calendar.autoupdatingCurrent
        guard let today = calendar.dateInterval(of: .day, for: now) else { return }
        if day != today {
            events = []
            reminders = []
            day = today
        }
        let store = Permissions.eventStore
        let generation = self.generation
        hasCalendarAccess = Permissions.isGranted(.calendars)
        hasReminderAccess = Permissions.isGranted(.reminders)
        if hasCalendarAccess {
            eventFetch = Task { [weak self] in
                let worker = Task.detached(priority: .utility) {
                    let predicate = store.predicateForEvents(withStart: today.start, end: today.end, calendars: nil)
                    return store.events(matching: predicate).compactMap(Self.eventEntry)
                }
                let entries = await withTaskCancellationHandler {
                    await worker.value
                } onCancel: {
                    worker.cancel()
                }
                guard let self, self.generation == generation else { return }
                self.events = entries
            }
        } else {
            events = []
        }
        if showReminders, hasReminderAccess {
            reminderFetch = store.fetchReminders(matching: store.predicateForReminders(in: nil)) { [weak self] items in
                let entries = items?.compactMap { Self.reminderEntry($0, on: today, calendar: calendar) } ?? []
                Task { @MainActor in
                    guard let self, self.generation == generation else { return }
                    self.reminderFetch = nil
                    self.reminders = entries
                }
            }
        } else {
            reminders = []
        }
    }

    private nonisolated static func eventEntry(_ event: EKEvent) -> TodayEntry? {
        guard !Task.isCancelled, event.status != .canceled, let start = event.startDate else { return nil }
        return TodayEntry(id: "event:\(event.eventIdentifier ?? event.calendarItemIdentifier):\(start.timeIntervalSinceReferenceDate)",
                          title: event.title ?? "Untitled Event", date: start, allDay: event.isAllDay,
                          kind: .event, end: event.endDate, busy: event.availability != .free)
    }

    private nonisolated static func reminderEntry(_ reminder: EKReminder, on day: DateInterval,
                                                   calendar: Calendar) -> TodayEntry? {
        guard let due = reminder.dueDateComponents else { return nil }
        var dueCalendar = due.calendar ?? Calendar(identifier: .gregorian)
        dueCalendar.timeZone = due.timeZone ?? calendar.timeZone
        guard let date = dueCalendar.date(from: due), date >= day.start, date < day.end else { return nil }
        return TodayEntry(id: "reminder:\(reminder.calendarItemIdentifier)", title: reminder.title ?? "Untitled Reminder",
                          date: date, allDay: due.hour == nil, kind: .reminder, completed: reminder.isCompleted)
    }

    func notchView() -> AnyView { AnyView(TodayNotchView(module: self)) }
    func widgetView() -> AnyView? { AnyView(TodayWidget(module: self)) }
    func settingsView() -> AnyView? { AnyView(TodaySettings(module: self)) }
}

private struct TodaySettings: View {
    @ObservedObject var module: TodayModule

    var body: some View {
        Form {
            Section("Sources") {
                if !module.hasCalendarAccess {
                    Button("Grant Calendar access") { module.request(.calendars) }
                }
                Toggle("Include reminders", isOn: $module.showReminders)
                if module.showReminders, !module.hasReminderAccess {
                    Button("Grant Reminders access") { module.request(.reminders) }
                }
            }
            Section("Timeline") {
                Toggle("Show bedtime", isOn: $module.showBedtime)
                if module.showBedtime {
                    DatePicker("Bedtime", selection: $module.bedtime, displayedComponents: .hourAndMinute)
                }
            }
        }
        .formStyle(.grouped)
    }
}

private struct TodayNotchView: View {
    @ObservedObject var module: TodayModule

    var body: some View {
        HStack(spacing: 10) {
            NotchCard {
                VStack(alignment: .leading, spacing: 7) {
                    NotchLabel(text: "Today")
                    Text(module.now.formatted(.dateTime.weekday(.wide).month(.abbreviated).day()))
                        .font(.system(size: 15, weight: .semibold))
                    Divider()
                    Text(module.hasCalendarAccess ? "\(module.events.count) events" : "Events unavailable")
                    if module.showReminders {
                        Text(module.hasReminderAccess ? "\(module.reminders.count) reminders" : "Reminders unavailable")
                    }
                    Text("Local task count unavailable")
                    Spacer(minLength: 3)
                    Text(module.freeTime).fontWeight(.semibold).foregroundStyle(Theme.accent)
                    if !module.hasCalendarAccess {
                        Button("Grant Calendar access") { module.request(.calendars) }
                            .controlSize(.small)
                    }
                }
                .foregroundStyle(Theme.secondary)
            }
            .frame(width: 162)
            NotchCard {
                ScrollView {
                    VStack(alignment: .leading, spacing: 7) {
                        ForEach(module.timeline) { entry in row(entry) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .font(.system(size: 12))
    }

    private func row(_ entry: TodayEntry) -> some View {
        HStack(spacing: 7) {
            Text(entry.allDay ? "All day" : entry.date.formatted(date: .omitted, time: .shortened))
                .monospacedDigit()
                .frame(width: 70, alignment: .trailing)
            Image(systemName: entry.symbol)
                .frame(width: 16)
                .accessibilityHidden(true)
            Text(entry.title).lineLimit(1).strikethrough(entry.completed)
            if entry.kind == .now {
                Rectangle().fill(Theme.accent).frame(height: 1).accessibilityHidden(true)
            }
        }
        .foregroundStyle(entry.kind == .now ? Theme.accent : .white)
        .opacity(entry.isPast(at: module.now) ? 0.53 : 1)
        .accessibilityElement(children: .combine)
    }
}

private struct TodayWidget: View {
    @ObservedObject var module: TodayModule

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            NotchLabel(text: "Today")
            if module.upcoming.isEmpty {
                Text(module.hasCalendarAccess ? "Nothing else today" : "Calendar access needed")
                    .foregroundStyle(Theme.secondary)
            }
            ForEach(module.upcoming) { entry in
                Label(entry.title, systemImage: entry.symbol).fontWeight(.medium).lineLimit(1)
                Text(entry.allDay ? "All day" : entry.date.formatted(date: .omitted, time: .shortened))
                    .foregroundStyle(Theme.secondary)
            }
        }
        .font(.system(size: 11))
    }
}
