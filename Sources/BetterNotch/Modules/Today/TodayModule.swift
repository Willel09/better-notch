import EventKit
import Combine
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
    let preferredHeight: CGFloat = 254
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
    private var taskChanges: AnyCancellable?
    private var registryChanges: AnyCancellable?
    private var boundTasks: TasksModule?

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
        let duration = Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated).locale(BNFormat.locale))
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

    /// Looks Tasks up lazily so enabling it after Today started still updates the timeline.
    private func bindTasks() {
        guard let tasks = ModuleRegistry.shared.module("tasks") as? TasksModule, tasks !== boundTasks else { return }
        boundTasks = tasks
        taskChanges = tasks.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }

    func start() {
        guard timer == nil else { return }
        bindTasks()
        registryChanges = ModuleRegistry.shared.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
            Task { @MainActor in self?.bindTasks() }
        }
        observer = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        refresh()
    }

    func stop() {
        taskChanges = nil
        registryChanges = nil
        boundTasks = nil
        timer?.invalidate()
        timer = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        cancelFetches()
        day = nil
        events = []
        reminders = []
    }

    fileprivate func accessChanged() { refresh() }

    /// Cheap minute tick: moves the "now" marker; refetches only when the day or permissions changed.
    private func tick() {
        guard timer != nil else { return }
        let cal = Calendar.autoupdatingCurrent
        let dayChanged = day.map { !cal.isDate($0.start, inSameDayAs: Date()) } ?? true
        if dayChanged || hasCalendarAccess != Permissions.isGranted(.calendars)
            || hasReminderAccess != Permissions.isGranted(.reminders) {
            refresh()
        } else {
            now = Date()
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
                    return store.events(matching: predicate).compactMap { Self.eventEntry($0, on: today) }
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
            // Bounded queries (due today / completed today) instead of loading every reminder.
            let open = store.predicateForIncompleteReminders(withDueDateStarting: today.start, ending: today.end, calendars: nil)
            let done = store.predicateForCompletedReminders(withCompletionDateStarting: today.start, ending: today.end, calendars: nil)
            reminderFetch = store.fetchReminders(matching: open) { [weak self] items in
                let first = items?.compactMap { Self.reminderEntry($0, on: today, calendar: calendar) } ?? []
                Task { @MainActor in
                    guard let self, self.generation == generation else { return }
                    self.reminders = first
                    self.reminderFetch = store.fetchReminders(matching: done) { [weak self] items in
                        let second = items?.compactMap { Self.reminderEntry($0, on: today, calendar: calendar) } ?? []
                        Task { @MainActor in
                            guard let self, self.generation == generation else { return }
                            self.reminderFetch = nil
                            let known = Set(first.map(\.id))
                            self.reminders = first + second.filter { !known.contains($0.id) }
                        }
                    }
                }
            }
        } else {
            reminders = []
        }
    }

    private nonisolated static func eventEntry(_ event: EKEvent, on day: DateInterval) -> TodayEntry? {
        guard !Task.isCancelled, event.status != .canceled, let start = event.startDate else { return nil }
        if event.attendees?.contains(where: { $0.isCurrentUser && $0.participantStatus == .declined }) == true { return nil }
        // A timed event that began before today continues into it: show it from the start of the day.
        let shown = max(start, day.start)
        return TodayEntry(id: "event:\(event.eventIdentifier ?? event.calendarItemIdentifier):\(start.timeIntervalSinceReferenceDate)",
                          title: event.title ?? "Untitled Event", date: shown, allDay: event.isAllDay,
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
            Section {
                if !module.hasCalendarAccess {
                    EventKitAccessView(type: .event, compact: true) { module.accessChanged() }
                }
                Toggle("Include reminders", isOn: $module.showReminders)
                if module.showReminders, !module.hasReminderAccess {
                    EventKitAccessView(type: .reminder, compact: true) { module.accessChanged() }
                }
            } header: {
                Text("Sources")
            } footer: {
                Text("Today combines your calendar events, reminders due today and tasks from the Tasks module. Declined events are hidden.")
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

    private var items: [TodayEntry] { module.events + module.reminders + module.tasks }

    var body: some View {
        let timeline = module.timeline
        let all = items
        let done = all.filter { $0.isPast(at: module.now) }.count
        return VStack(alignment: .leading, spacing: 8) {
            NotchHeader("Day Progress", subtitle: "\(all.count) item\(all.count == 1 ? "" : "s") today", chip: { EmptyView() }) {
                if module.hasCalendarAccess { NotchChip(module.freeTime, symbol: "clock") }
            }
            HStack(alignment: .top, spacing: 12) {
                summary(all: all, done: done).frame(width: 170)
                NotchVDivider()
                if timeline.count <= 1, module.hasCalendarAccess {
                    VStack(spacing: 6) {
                        Image(systemName: "sun.horizon").font(.system(size: 22)).foregroundStyle(Theme.tertiary)
                        Text("Your day is clear").font(.system(size: 12, weight: .semibold))
                        Text("Events and due items will appear on this timeline.")
                            .font(.system(size: 10)).foregroundStyle(Theme.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView(showsIndicators: false) {
                            VStack(alignment: .leading, spacing: 0) {
                                ForEach(timeline) { entry in row(entry).id(entry.id) }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .onAppear { proxy.scrollTo("now", anchor: .center) }
                    }
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .font(.system(size: 11))
    }

    // MARK: Summary

    private func summary(all: [TodayEntry], done: Int) -> some View {
        let percent = all.isEmpty ? 0 : Int((Double(done) / Double(all.count) * 100).rounded())
        return VStack(alignment: .leading, spacing: 5) {
            Text("Today").font(.system(size: 13, weight: .bold)).foregroundStyle(.white)
            Text(module.now.bnFormatted(.dateTime.weekday(.wide).month(.abbreviated).day()))
                .font(.system(size: 9)).foregroundStyle(Theme.secondary)
            NotchLabel(text: "Completion").padding(.top, 3)
            HStack {
                Text("\(done) of \(all.count) done").font(.system(size: 10))
                Spacer()
                Text("\(percent)%").font(.system(size: 10, weight: .bold).monospacedDigit()).foregroundStyle(Theme.blue)
            }
            NotchBar(value: all.isEmpty ? 0 : Double(done) / Double(all.count), tint: Theme.blue)
            NotchLabel(text: "On this timeline").padding(.top, 3)
            countRow("calendar", "Events", module.events.count)
            countRow("bell", "Reminders", module.reminders.count)
            countRow("checklist", "Tasks", module.tasks.count)
            countRow("moon.fill", "Bedtime", module.showBedtime ? 1 : 0)
            Spacer(minLength: 0)
            HStack(spacing: 5) {
                NotchChip("Calendar", symbol: "calendar") { Notch.open(tab: "calendar") }
                NotchChip("Tasks", symbol: "checklist") { Notch.open(tab: "tasks") }
            }
        }
    }

    private func countRow(_ symbol: String, _ label: String, _ count: Int) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).font(.system(size: 9)).foregroundStyle(Theme.secondary).frame(width: 12)
            Text(label).font(.system(size: 10)).foregroundStyle(.white.opacity(0.85))
            Spacer()
            Text("\(count)").font(.system(size: 10, weight: .semibold).monospacedDigit()).foregroundStyle(Theme.secondary)
        }
    }

    // MARK: Timeline

    private func detail(_ entry: TodayEntry) -> String {
        if entry.allDay { return entry.kind == .event ? "All day" : "Due today" }
        let start = entry.date.bnFormatted(date: .omitted, time: .shortened)
        guard let end = entry.end, end > entry.date else { return start }
        let minutes = Int(end.timeIntervalSince(entry.date) / 60)
        let length = Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated).locale(BNFormat.locale))
        return "\(start) – \(end.bnFormatted(date: .omitted, time: .shortened)) (\(length))"
    }

    private func capsuleHeight(_ entry: TodayEntry) -> CGFloat {
        guard let end = entry.end, end > entry.date else { return 14 }
        return min(34, max(14, CGFloat(end.timeIntervalSince(entry.date) / 3600) * 18))
    }

    private func row(_ entry: TodayEntry) -> some View {
        let isNow = entry.kind == .now
        let past = entry.isPast(at: module.now)
        return HStack(alignment: .center, spacing: 8) {
            Text(entry.allDay ? "All day" : entry.date.bnFormatted(date: .omitted, time: .shortened))
                .font(.system(size: 9, weight: isNow ? .bold : .medium).monospacedDigit())
                .foregroundStyle(isNow ? Theme.blue : Theme.secondary)
                .frame(width: 50, alignment: .trailing)
            ZStack {
                Rectangle().fill(Theme.divider).frame(width: 1)
                if isNow {
                    Circle().fill(Theme.red).frame(width: 7, height: 7)
                } else if entry.kind == .bedtime {
                    Image(systemName: "moon.fill").font(.system(size: 9)).foregroundStyle(Theme.purple)
                        .background(Circle().fill(.black).frame(width: 14, height: 14))
                } else {
                    Capsule().fill(entry.kind == .event ? Theme.blue : Theme.orange)
                        .frame(width: 10, height: capsuleHeight(entry))
                        .overlay(Image(systemName: entry.kind == .event ? "calendar" : "checklist")
                            .font(.system(size: 6, weight: .bold)).foregroundStyle(.white))
                        .opacity(past ? 0.45 : 1)
                }
            }
            .frame(width: 14, height: 38)
            if isNow {
                Text("Now").font(.system(size: 10, weight: .bold)).foregroundStyle(Theme.red)
                Rectangle().fill(Theme.red.opacity(0.5)).frame(height: 1)
            } else {
                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.title).font(.system(size: 11, weight: .bold)).strikethrough(entry.completed)
                        .lineLimit(1).notchHelp(entry.title)
                    Text(detail(entry)).font(.system(size: 9)).foregroundStyle(Theme.secondary).lineLimit(1)
                }
                .opacity(past ? 0.55 : 1)
                Spacer(minLength: 4)
                if entry.kind != .bedtime {
                    Image(systemName: past ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 14)).foregroundStyle(past ? Theme.blue : Theme.tertiary)
                        .accessibilityLabel(past ? "Done" : "Not done")
                }
            }
        }
        .foregroundStyle(.white)
        .accessibilityElement(children: .combine)
    }
}

private struct TodayWidget: View {
    @ObservedObject var module: TodayModule
    @Environment(\.dashboardTitlesWidget) private var titled

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                if !titled { NotchLabel(text: "Today") }
                Spacer(minLength: 0)
                Text(module.now.bnFormatted(.dateTime.weekday(.abbreviated).day())).foregroundStyle(Theme.tertiary)
            }
            if module.upcoming.isEmpty {
                Spacer(minLength: 0)
                Image(systemName: module.hasCalendarAccess ? "checkmark.circle" : "lock").foregroundStyle(Theme.accent)
                Text(module.hasCalendarAccess ? "Nothing else today" : "Calendar access needed")
                    .foregroundStyle(Theme.secondary)
                Spacer(minLength: 0)
            }
            ForEach(module.upcoming) { entry in
                VStack(alignment: .leading, spacing: 0) {
                    Text(entry.title).fontWeight(.medium).lineLimit(1).notchHelp(entry.title)
                    Text(entry.allDay ? "All day" : entry.date.bnFormatted(date: .omitted, time: .shortened))
                        .font(.system(size: 10)).foregroundStyle(Theme.accent)
                }
            }
            if !module.upcoming.isEmpty { Spacer(minLength: 0) }
        }
        .font(.system(size: 11))
    }
}
