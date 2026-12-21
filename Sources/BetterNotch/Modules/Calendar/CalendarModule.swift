import AppKit
import EventKit
import SwiftUI

fileprivate struct CalendarEntry: Identifiable {
    let id: String
    let title: String
    let start: Date
    let end: Date
    let allDay: Bool
    let color: CGColor
    var location = ""
    var notes = ""
    var joinURL: URL?
    var isReminder = false

    static func meetingURL(_ event: EKEvent) -> URL? {
        let text = [event.location, event.notes].compactMap { $0 }.joined(separator: "\n")
        let matches = linkDetector?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? []
        return ([event.url].compactMap { $0 } + matches.compactMap(\.url)).first { url in
            guard ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
                  let host = url.host?.lowercased() else { return false }
            return ["zoom.us", "zoom.com", "zoomgov.com", "meet.google.com", "teams.microsoft.com",
                    "teams.live.com", "teams.cloud.microsoft"].contains { host == $0 || host.hasSuffix(".\($0)") }
        }
    }

    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
}

@MainActor
final class CalendarModule: NotchModule, ObservableObject {
    let id = "calendar"
    let title = "Calendar"
    let symbol = "calendar"
    let category = ModuleCategory.productivity
    let summary = "Upcoming events and reminders with countdowns to your next meeting."
    let hasNotchTab = true
    let preferredHeight: CGFloat = 226
    var permissions: [PermissionKind] { showReminders ? [.calendars, .reminders] : [.calendars] }

    // nil means all calendars, including ones added later. An empty selection means none.
    @AppStorage(prefKey("calendar", "selectedCalendars")) private var selectedCalendarsJSON = ""
    @AppStorage(prefKey("calendar", "showReminders")) fileprivate var showReminders = false {
        didSet { refresh() }
    }
    @AppStorage(prefKey("calendar", "liveLeadMinutes")) fileprivate var liveLeadMinutes = 15 {
        didSet {
            objectWillChange.send()
            updateActivity()
        }
    }

    @Published fileprivate private(set) var hasAccess = false
    @Published fileprivate private(set) var hasReminderAccess = false
    @Published fileprivate private(set) var loaded = false
    @Published fileprivate private(set) var calendars: [EKCalendar] = []
    @Published fileprivate private(set) var selectedDay = Calendar.autoupdatingCurrent.startOfDay(for: Date())
    @Published fileprivate private(set) var now = Date()
    @Published private var events: [CalendarEntry] = []
    @Published private var reminders: [CalendarEntry] = []
    @Published private var upcoming: [CalendarEntry] = []
    private var timer: Timer?
    private var observer: NSObjectProtocol?
    private var pendingRefresh: Task<Void, Never>?
    private var pendingReminders: Any?
    private var generation = 0
    private var activityStart: Date?
    private var activityMinutes: Int?

    fileprivate var week: DateInterval? {
        Calendar.autoupdatingCurrent.dateInterval(of: .weekOfYear, for: selectedDay)
    }

    fileprivate var nextEvent: CalendarEntry? { upcoming.first { $0.start > now } }

    fileprivate var selection: Set<String>? {
        guard let data = selectedCalendarsJSON.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(Set<String>.self, from: data)
    }

    fileprivate func selectCalendars(_ ids: Set<String>?) {
        let data = ids.flatMap { try? JSONEncoder().encode($0.sorted()) }
        selectedCalendarsJSON = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
        refresh()
    }

    func start() {
        guard timer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged,
                                                          object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        refresh()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        cancelFetches()
        clearActivity()
        loaded = false
        events = []
        reminders = []
        upcoming = []
    }

    fileprivate func accessChanged() { refresh() }

    fileprivate func selectDay(_ date: Date) {
        let previousWeek = week
        selectedDay = Calendar.autoupdatingCurrent.startOfDay(for: date)
        if week != previousWeek {
            events = []
            reminders = []
            refresh()
        }
    }

    fileprivate func entries(on date: Date) -> [CalendarEntry] {
        guard let day = Calendar.autoupdatingCurrent.dateInterval(of: .day, for: date) else { return [] }
        return (events + reminders).filter { $0.start < day.end && ($0.end > day.start || $0.start >= day.start) }
            .sorted { ($0.start, $0.title) < ($1.start, $1.title) }
    }

    private func tick() {
        guard timer != nil else { return }
        let previous = now
        now = Date()
        if !Calendar.autoupdatingCurrent.isDate(previous, inSameDayAs: now) {
            if Calendar.autoupdatingCurrent.isDate(selectedDay, inSameDayAs: previous) {
                selectedDay = Calendar.autoupdatingCurrent.startOfDay(for: now)
            }
            refresh()
        } else if hasAccess != Permissions.isGranted(.calendars)
                    || hasReminderAccess != Permissions.isGranted(.reminders)
                    || (nextEvent == nil && upcoming.contains { $0.start > previous }) {
            refresh()
        } else {
            updateActivity()
        }
    }

    private func cancelFetches() {
        generation += 1
        pendingRefresh?.cancel()
        pendingRefresh = nil
        if let pendingReminders { Permissions.eventStore.cancelFetchRequest(pendingReminders) }
        pendingReminders = nil
    }

    private func refresh() {
        guard timer != nil else { return }
        cancelFetches()
        now = Date()
        hasAccess = Permissions.isGranted(.calendars)
        hasReminderAccess = Permissions.isGranted(.reminders)
        guard hasAccess, let week else {
            calendars = []
            events = []
            reminders = []
            upcoming = []
            loaded = true
            clearActivity()
            return
        }

        let store = Permissions.eventStore
        calendars = store.calendars(for: .event).sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        let ids = selection
        let included = calendars.filter { ids?.contains($0.calendarIdentifier) ?? true }
        let date = now
        let generation = self.generation
        pendingRefresh = Task { [weak self] in
            let worker = Task.detached(priority: .userInitiated) {
                guard !included.isEmpty else { return ([CalendarEntry](), [CalendarEntry]()) }
                let weekEvents = Self.events(in: week, store: store, calendars: included).map(Self.entry)
                let calendar = Calendar.autoupdatingCurrent
                var start = date
                for days in [7, 30, 365] {
                    if Task.isCancelled { break }
                    guard let end = calendar.date(byAdding: .day, value: days, to: date) else { break }
                    let interval = DateInterval(start: start, end: end)
                    let future = Self.events(in: interval, store: store, calendars: included)
                        .filter { $0.startDate > date && $0.startDate < end && $0.status != .canceled }
                        .sorted { $0.startDate < $1.startDate }.map(Self.entry)
                    if !future.isEmpty { return (weekEvents, future) }
                    start = end
                }
                return (weekEvents, [])
            }
            let (events, upcoming) = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard let self, self.generation == generation else { return }
            self.events = events
            self.upcoming = upcoming
            self.loaded = true
            self.updateActivity()
        }
        if showReminders, hasReminderAccess {
            let predicate = store.predicateForIncompleteReminders(withDueDateStarting: week.start,
                                                                  ending: week.end, calendars: nil)
            pendingReminders = store.fetchReminders(matching: predicate) { [weak self] items in
                let entries = items?.compactMap(Self.reminderEntry) ?? []
                Task { @MainActor in
                    guard let self, self.generation == generation else { return }
                    self.pendingReminders = nil
                    self.reminders = entries
                }
            }
        } else {
            reminders = []
        }
    }

    private nonisolated static func events(in interval: DateInterval, store: EKEventStore,
                                           calendars: [EKCalendar]) -> [EKEvent] {
        let predicate = store.predicateForEvents(withStart: interval.start, end: interval.end, calendars: calendars)
        return store.events(matching: predicate)
    }

    private nonisolated static func entry(_ event: EKEvent) -> CalendarEntry {
        CalendarEntry(id: "event:\(event.eventIdentifier ?? event.calendarItemIdentifier):\(event.startDate.timeIntervalSinceReferenceDate)",
                      title: event.title ?? "Untitled Event", start: event.startDate, end: event.endDate,
                      allDay: event.isAllDay, color: event.calendar.cgColor ?? NSColor.systemBlue.cgColor,
                      location: event.location ?? "", notes: event.notes ?? "", joinURL: CalendarEntry.meetingURL(event))
    }

    private nonisolated static func reminderEntry(_ reminder: EKReminder) -> CalendarEntry? {
        guard let due = reminder.dueDateComponents,
              let date = (due.calendar ?? Calendar(identifier: .gregorian)).date(from: due) else { return nil }
        return CalendarEntry(id: "reminder:\(reminder.calendarItemIdentifier)", title: reminder.title ?? "Untitled Reminder",
                             start: date, end: date, allDay: due.hour == nil,
                             color: reminder.calendar.cgColor ?? NSColor.systemOrange.cgColor,
                             notes: reminder.notes ?? "", isReminder: true)
    }

    private func clearActivity() {
        guard activityStart != nil else { return }
        activityStart = nil
        activityMinutes = nil
        LiveActivityCenter.shared.remove(id)
    }

    private func updateActivity() {
        guard timer != nil, let event = upcoming.first(where: { !$0.allDay && $0.start > now }),
              event.start.timeIntervalSince(now) <= Double(liveLeadMinutes) * 60 else {
            clearActivity()
            return
        }
        let minutes = Int(ceil(event.start.timeIntervalSince(now) / 60))
        guard activityStart != event.start || activityMinutes != minutes else { return }
        activityStart = event.start
        activityMinutes = minutes
        LiveActivityCenter.shared.set(LiveActivity(
            id: id, priority: 20,
            leading: AnyView(Image(systemName: symbol).foregroundStyle(Theme.accent).accessibilityLabel("Upcoming event")),
            trailing: AnyView(Text("\(minutes) min").font(.system(size: 11, weight: .semibold).monospacedDigit())),
            expires: event.start
        ))
    }

    private var joinableEntry: CalendarEntry? {
        let soon = now.addingTimeInterval(3600)
        return (events + upcoming).filter { $0.joinURL != nil && !$0.allDay && $0.end > now && $0.start <= soon }
            .min { $0.start < $1.start }
    }

    func quickActions() -> [QuickAction] {
        [
            QuickAction(id: "calendar.open", title: "Open Calendar tab", symbol: "calendar", keywords: ["agenda", "events"]) {
                Notch.open(tab: "calendar")
            },
            QuickAction(id: "calendar.join", title: "Join next meeting", symbol: "video", keywords: ["zoom", "meet", "teams"]) { [weak self] in
                guard let self else { return }
                if let url = self.joinableEntry?.joinURL { NSWorkspace.shared.open(url) }
                else { Notch.open(tab: "calendar") }
            },
        ]
    }

    func notchView() -> AnyView { AnyView(CalendarNotchView(module: self)) }
    func widgetView() -> AnyView? { AnyView(CalendarWidget(module: self)) }
    func settingsView() -> AnyView? { AnyView(CalendarSettings(module: self)) }
}

private struct CalendarNotchView: View {
    @ObservedObject var module: CalendarModule
    @State private var search = ""

    var body: some View {
        if module.hasAccess {
            HStack(spacing: 10) {
                NotchCard { weekStrip }.frame(width: 220)
                NotchCard {
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(spacing: 6) {
                            Image(systemName: "magnifyingglass").foregroundStyle(Theme.secondary)
                            TextField("Search this day", text: $search)
                                .textFieldStyle(.plain)
                                .accessibilityLabel("Search this day’s events")
                        }
                        Divider()
                        agenda
                    }
                }
            }
            .font(.system(size: 12))
        } else {
            EventKitAccessView(type: .event) { module.accessChanged() }
        }
    }

    private var weekStrip: some View {
        let calendar = Calendar.autoupdatingCurrent
        let days = (0..<7).compactMap { offset in
            module.week.flatMap { calendar.date(byAdding: .day, value: offset, to: $0.start) }
        }
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(module.selectedDay.formatted(.dateTime.month(.wide).year()))
                    .fontWeight(.semibold)
                Spacer()
                weekButton("chevron.left", label: "Previous week", days: -7)
                weekButton("chevron.right", label: "Next week", days: 7)
            }
            HStack(spacing: 2) {
                ForEach(days, id: \.self) { date in
                    let selected = calendar.isDate(date, inSameDayAs: module.selectedDay)
                    let today = calendar.isDate(date, inSameDayAs: module.now)
                    let hasEntries = !module.entries(on: date).isEmpty
                    Button { module.selectDay(date) } label: {
                        VStack(spacing: 4) {
                            Text(date.formatted(.dateTime.weekday(.narrow))).foregroundStyle(selected ? .black : Theme.secondary)
                            Text(date.formatted(.dateTime.day())).fontWeight(today ? .bold : .medium)
                            Circle().fill(hasEntries ? (selected ? .black : Theme.accent) : .clear)
                                .frame(width: 4, height: 4)
                        }
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .foregroundStyle(selected ? .black : (today ? Theme.accent : .white))
                        .background(selected ? Theme.accent : .clear, in: RoundedRectangle(cornerRadius: 7))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(date.formatted(date: .complete, time: .omitted))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            Button("Today") { module.selectDay(Date()) }.controlSize(.small)
        }
    }

    private func weekButton(_ symbol: String, label: String, days: Int) -> some View {
        NotchIconButton(symbol: symbol, size: 23, help: label) {
            if let date = Calendar.autoupdatingCurrent.date(byAdding: .day, value: days, to: module.selectedDay) {
                module.selectDay(date)
            }
        }
        .accessibilityLabel(label)
    }

    private var agenda: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let entries = module.entries(on: module.selectedDay).filter { entry in
            query.isEmpty || [entry.title, entry.location, entry.notes].contains { $0.localizedStandardContains(query) }
        }
        return ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text(module.selectedDay.formatted(.dateTime.weekday(.wide).month(.abbreviated).day()))
                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.secondary)
                if entries.isEmpty {
                    Text(!module.loaded ? "Loading…" :
                            module.selection?.isEmpty == true ? "No calendars selected. Choose some in Calendar settings." :
                            query.isEmpty ? "Nothing scheduled." : "No matching events.")
                        .foregroundStyle(Theme.secondary)
                }
                ForEach(entries) { entry in row(entry) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func row(_ entry: CalendarEntry) -> some View {
        let remaining = Int(ceil(entry.start.timeIntervalSince(module.now) / 60))
        let day = Calendar.autoupdatingCurrent
        let time = entry.allDay ? (entry.isReminder ? "Due" : "All day") :
            (day.isDate(entry.start, inSameDayAs: module.selectedDay) ? entry.start.formatted(date: .omitted, time: .shortened) : "Continues")
        return HStack(spacing: 7) {
            Capsule().fill(Color(cgColor: entry.color)).frame(width: 3, height: 27)
            Text(time).foregroundStyle(Theme.secondary).frame(width: 57, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                if entry.isReminder {
                    Label(entry.title, systemImage: "checklist").lineLimit(1)
                } else {
                    Text(entry.title).fontWeight(.medium).lineLimit(1)
                }
                if !entry.location.isEmpty {
                    Text(entry.location).font(.system(size: 10)).foregroundStyle(Theme.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if !entry.allDay, remaining > 0 {
                let countdown = remaining <= 60 ? "in \(remaining) min" :
                    entry.start.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
                Text(countdown).font(.system(size: 10).monospacedDigit()).foregroundStyle(Theme.accent)
            }
            if let url = entry.joinURL {
                Link("Join", destination: url).foregroundStyle(Theme.accent)
                    .accessibilityLabel("Join \(entry.title)")
            }
        }
        .opacity(!entry.allDay && entry.end < module.now ? 0.5 : 1)
        .help([entry.title, entry.location].filter { !$0.isEmpty }.joined(separator: "\n"))
    }
}

private struct CalendarWidget: View {
    @ObservedObject var module: CalendarModule

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            NotchLabel(text: "Next event")
            if let event = module.nextEvent {
                Text(event.title).fontWeight(.semibold).lineLimit(2).help(event.title)
                Text(event.allDay
                     ? event.start.formatted(.dateTime.month(.abbreviated).day()) + " · All day"
                     : event.start.formatted(.dateTime.month(.abbreviated).day().hour().minute()))
                    .foregroundStyle(Theme.secondary)
            } else {
                Text(module.hasAccess ? (module.loaded ? "No upcoming events" : "Loading…") : "Calendar access needed")
                    .foregroundStyle(Theme.secondary)
            }
        }
        .font(.system(size: 12))
    }
}

private struct CalendarSettings: View {
    @ObservedObject var module: CalendarModule

    var body: some View {
        Form {
            Section("Calendars") {
                if module.hasAccess {
                    Toggle("All calendars", isOn: Binding(
                        get: { module.selection == nil },
                        set: { module.selectCalendars($0 ? nil : Set(module.calendars.map(\.calendarIdentifier))) }
                    ))
                    ForEach(module.calendars, id: \.calendarIdentifier) { calendar in
                        let id = calendar.calendarIdentifier
                        Toggle(calendar.title, isOn: Binding(
                            get: { module.selection?.contains(id) ?? true },
                            set: { enabled in
                                var selection = module.selection ?? Set(module.calendars.map(\.calendarIdentifier))
                                if enabled { selection.insert(id) } else { selection.remove(id) }
                                module.selectCalendars(selection)
                            }
                        ))
                        .disabled(module.selection == nil)
                    }
                } else {
                    EventKitAccessView(type: .event, compact: true) { module.accessChanged() }
                }
            }
            Section {
                Toggle("Show reminders with due dates", isOn: $module.showReminders)
                if module.showReminders, !module.hasReminderAccess {
                    EventKitAccessView(type: .reminder, compact: true) { module.accessChanged() }
                }
                Stepper(value: $module.liveLeadMinutes, in: 0...60) {
                    Text(module.liveLeadMinutes == 0 ? "Live activity off" : "Live activity: \(module.liveLeadMinutes) min before")
                }
            } header: {
                Text("Agenda")
            } footer: {
                Text("The live activity shows a countdown beside the notch shortly before your next timed event. Calendar and reminders stay on this Mac.")
            }
        }
        .formStyle(.grouped)
    }
}
