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
    var calendarTitle = ""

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
    var preferredHeight: CGFloat {
        guard hasAccess else { return 100 }
        if detailOpen { return 190 }
        let cal = Calendar.autoupdatingCurrent
        let mode = UserDefaults.standard.string(forKey: prefKey("calendar", "viewMode")) ?? "week"
        let rowH: CGFloat = 38
        switch mode {
        case "month":
            let weeks = cal.range(of: .weekOfYear, in: .month, for: selectedDay)?.count ?? 6
            return min(254, 44 + 11 + CGFloat(min(weeks, 6)) * 29)
        case "list":
            var groups = 0, rows = 0
            for offset in 0..<7 {
                guard let d = week.flatMap({ cal.date(byAdding: .day, value: offset, to: $0.start) }) else { continue }
                let n = entries(on: d).count
                if n > 0 { groups += 1; rows += n }
            }
            if rows == 0 { return 100 }
            return min(254, max(100, 38 + CGFloat(groups) * 18 + CGFloat(rows) * rowH))
        default:
            let n = entries(on: selectedDay).count
            return min(254, max(110, 38 + CGFloat(min(max(n, 1), 5)) * rowH + 8))
        }
    }
    fileprivate var detailOpen = false { didSet { heightChanged() } }
    private func heightChanged() { NotificationCenter.default.post(name: .notchTabContentChanged, object: id) }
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

    @Published fileprivate private(set) var hasAccess = false { didSet { if oldValue != hasAccess { heightChanged() } } }
    @Published fileprivate private(set) var hasReminderAccess = false
    @Published fileprivate private(set) var loaded = false
    @Published fileprivate private(set) var calendars: [EKCalendar] = []
    @Published fileprivate private(set) var selectedDay = Calendar.autoupdatingCurrent.startOfDay(for: Date()) { didSet { heightChanged() } }
    @Published fileprivate private(set) var now = Date()
    @Published private var events: [CalendarEntry] = [] { didSet { rebuildDays() } }
    @Published private var reminders: [CalendarEntry] = [] { didSet { rebuildDays() } }
    private var byDay: [Date: [CalendarEntry]] = [:]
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

    @Published fileprivate private(set) var monthMode = false

    /// Interval fetched from EventKit: the visible month grid in month mode, otherwise the week.
    fileprivate var range: DateInterval? {
        let cal = Calendar.autoupdatingCurrent
        if monthMode, let month = cal.dateInterval(of: .month, for: selectedDay),
           let first = cal.dateInterval(of: .weekOfYear, for: month.start),
           let last = cal.dateInterval(of: .weekOfYear, for: month.end.addingTimeInterval(-1)) {
            return DateInterval(start: first.start, end: last.end)
        }
        return week
    }

    fileprivate func setMonthMode(_ on: Bool) {
        guard monthMode != on else { return }
        monthMode = on
        events = []
        reminders = []
        refresh()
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
        let previousRange = range
        selectedDay = Calendar.autoupdatingCurrent.startOfDay(for: date)
        if range != previousRange {
            events = []
            reminders = []
            refresh()
        }
    }

    fileprivate func entries(on date: Date) -> [CalendarEntry] {
        byDay[Calendar.autoupdatingCurrent.startOfDay(for: date)] ?? []
    }

    /// Timed or all-day events still ahead today (fetched week plus the upcoming list).
    fileprivate var todayNext: [CalendarEntry] {
        let cal = Calendar.autoupdatingCurrent
        var all = entries(on: now)
        for entry in upcoming where cal.isDate(entry.start, inSameDayAs: now) && !all.contains(where: { $0.id == entry.id }) {
            all.append(entry)
        }
        return all.filter { !$0.isReminder && ($0.allDay || $0.end > now) }
            .sorted { ($0.allDay ? 0 : 1, $0.start) < ($1.allDay ? 0 : 1, $1.start) }
    }

    /// One pass per fetch: every entry is filed under each day it touches, already sorted.
    private func rebuildDays() {
        let cal = Calendar.autoupdatingCurrent
        var map: [Date: [CalendarEntry]] = [:]
        for entry in events + reminders {
            var day = cal.startOfDay(for: entry.start)
            var count = 0
            repeat {
                map[day, default: []].append(entry)
                guard let next = cal.date(byAdding: .day, value: 1, to: day) else { break }
                day = next
                count += 1
            } while day < entry.end && count < 62
        }
        byDay = map.mapValues { $0.sorted { ($0.start, $0.title) < ($1.start, $1.title) } }
        heightChanged()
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
        guard hasAccess, let week = range else {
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
                      location: event.location ?? "", notes: event.notes ?? "", joinURL: CalendarEntry.meetingURL(event),
                      calendarTitle: event.calendar.title)
    }

    private nonisolated static func reminderEntry(_ reminder: EKReminder) -> CalendarEntry? {
        guard let due = reminder.dueDateComponents,
              let date = (due.calendar ?? Calendar(identifier: .gregorian)).date(from: due) else { return nil }
        return CalendarEntry(id: "reminder:\(reminder.calendarItemIdentifier)", title: reminder.title ?? "Untitled Reminder",
                             start: date, end: date, allDay: due.hour == nil,
                             color: reminder.calendar.cgColor ?? NSColor.systemOrange.cgColor,
                             notes: reminder.notes ?? "", isReminder: true,
                             calendarTitle: reminder.calendar.title)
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

private enum CalendarViewMode: String { case week, list, month }

private struct CalendarNotchView: View {
    @ObservedObject var module: CalendarModule
    @AppStorage(prefKey("calendar", "viewMode")) private var modeRaw = CalendarViewMode.week.rawValue
    @State private var search = ""
    @State private var searching = false
    @State private var detail: CalendarEntry?
    @FocusState private var searchFocused: Bool

    private var mode: CalendarViewMode { CalendarViewMode(rawValue: modeRaw) ?? .week }
    private var cal: Calendar { Calendar.autoupdatingCurrent }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !module.hasAccess {
                NotchHeader("Calendar")
                EventKitAccessView(type: .event, compact: true) { module.accessChanged() }
            } else if let entry = detail {
                detailPage(entry)
            } else {
                header
                content
            }
        }
        .font(.system(size: 11))
        .onAppear { module.setMonthMode(mode == .month) }
        .onChange(of: modeRaw) {
            module.setMonthMode(mode == .month)
            NotificationCenter.default.post(name: .notchTabContentChanged, object: module.id)
        }
        .onChange(of: detail == nil) { module.detailOpen = detail != nil }
    }

    // MARK: Header

    private var header: some View {
        NotchHeader("Calendar", subtitle: module.selectedDay.bnFormatted(.dateTime.month(.wide).year())) {
            NotchChip("Today") { module.selectDay(Date()) }
        } trailing: {
            if searching {
                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass").font(.system(size: 9)).foregroundStyle(Theme.secondary)
                    TextField("Search events", text: $search).textFieldStyle(.plain).font(.system(size: 10))
                        .focused($searchFocused).frame(width: 120)
                        .accessibilityLabel("Search events")
                }
                .padding(.horizontal, 8).frame(height: 22)
                .background(Capsule().fill(Theme.card))
            }
            modeButton("rectangle.split.3x1", .week, "Week")
            modeButton("list.bullet", .list, "List")
            modeButton("square.grid.3x3", .month, "Month")
            NotchIconButton(symbol: "chevron.left", size: 22, help: "Previous") { step(-1) }
            NotchIconButton(symbol: "chevron.right", size: 22, help: "Next") { step(1) }
            NotchIconButton(symbol: "magnifyingglass", size: 22, help: "Search", tint: searching ? Theme.blue : .white) {
                searching.toggle()
                if searching { searchFocused = true } else { search = "" }
            }
        }
    }

    private func modeButton(_ symbol: String, _ value: CalendarViewMode, _ label: String) -> some View {
        NotchIconButton(symbol: symbol, size: 22, help: "\(label) view", tint: mode == value ? Theme.blue : .white) {
            modeRaw = value.rawValue
        }
    }

    private func step(_ direction: Int) {
        let component: Calendar.Component = mode == .month ? .month : .day
        let value = mode == .month ? direction : 7 * direction
        if let date = cal.date(byAdding: component, value: value, to: module.selectedDay) { module.selectDay(date) }
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        HStack(alignment: .top, spacing: 12) {
            switch mode {
            case .week:
                weekStrip.frame(width: 300)
                NotchVDivider()
                dayList(query: query)
            case .month:
                monthGrid.frame(width: 300)
                NotchVDivider()
                dayList(query: query)
            case .list:
                weekList(query: query)
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var weekStrip: some View {
        let days = (0..<7).compactMap { offset in
            module.week.flatMap { cal.date(byAdding: .day, value: offset, to: $0.start) }
        }
        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 0) {
                Text(module.selectedDay.bnFormatted(.dateTime.month(.abbreviated)))
                    .font(.system(size: 22, weight: .bold)).foregroundStyle(.white)
                Text(module.selectedDay.bnFormatted(.dateTime.year())).font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Theme.secondary)
            }
            .frame(width: 48, alignment: .leading)
            HStack(spacing: 0) {
                ForEach(days, id: \.self) { date in
                    let selected = cal.isDate(date, inSameDayAs: module.selectedDay)
                    let today = cal.isDate(date, inSameDayAs: module.now)
                    let has = !module.entries(on: date).isEmpty
                    Button { module.selectDay(date) } label: {
                        VStack(spacing: 3) {
                            Text(date.bnFormatted(.dateTime.weekday(.abbreviated)).uppercased())
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(today ? Theme.orange : Theme.tertiary)
                            Text(date.bnFormatted(.dateTime.day(.twoDigits)))
                                .font(.system(size: 17, weight: .bold).monospacedDigit())
                                .foregroundStyle(selected ? Theme.blue : .white.opacity(today ? 1 : 0.8))
                            Circle().fill(has ? Theme.blue : .clear).frame(width: 4, height: 4)
                        }
                        .frame(maxWidth: .infinity, minHeight: 56)
                        .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(selected ? Theme.blue.opacity(0.16) : .clear))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(date.bnFormatted(date: .complete, time: .omitted))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .center)
    }

    private var monthGrid: some View {
        let interval = cal.dateInterval(of: .month, for: module.selectedDay)
        let firstWeek = interval.flatMap { cal.dateInterval(of: .weekOfYear, for: $0.start) }
        let weeks: [Date] = {
            guard let interval, var cursor = firstWeek?.start else { return [] }
            var result: [Date] = []
            while cursor < interval.end {
                result.append(cursor)
                guard let next = cal.date(byAdding: .weekOfYear, value: 1, to: cursor) else { break }
                cursor = next
            }
            return result
        }()
        let symbols = (0..<7).map { cal.shortWeekdaySymbols[(cal.firstWeekday - 1 + $0) % 7] }
        return VStack(spacing: 1) {
            HStack(spacing: 0) {
                Color.clear.frame(width: 30)
                ForEach(symbols, id: \.self) { symbol in
                    Text(symbol.uppercased()).font(.system(size: 8, weight: .bold)).foregroundStyle(Theme.tertiary)
                        .frame(maxWidth: .infinity)
                }
            }
            ForEach(weeks, id: \.self) { start in
                HStack(spacing: 0) {
                    weekLabel(start).frame(width: 30)
                    ForEach(0..<7, id: \.self) { offset in
                        if let date = cal.date(byAdding: .day, value: offset, to: start) { dayCell(date, in: interval) }
                    }
                }
            }
        }
    }

    private func weekLabel(_ start: Date) -> some View {
        let days = (0..<7).compactMap { cal.date(byAdding: .day, value: $0, to: start) }
        let first = days.first { cal.component(.day, from: $0) == 1 }
        return VStack(spacing: 0) {
            if let first {
                Text(first.bnFormatted(.dateTime.month(.abbreviated)).uppercased())
                    .font(.system(size: 7, weight: .bold)).foregroundStyle(Theme.blue)
            }
            Text("\(cal.component(.weekOfYear, from: start))")
                .font(.system(size: 9, weight: .semibold).monospacedDigit()).foregroundStyle(Theme.tertiary)
        }
    }

    private func dayCell(_ date: Date, in month: DateInterval?) -> some View {
        let selected = cal.isDate(date, inSameDayAs: module.selectedDay)
        let today = cal.isDate(date, inSameDayAs: module.now)
        let inMonth = month.map { $0.contains(date) } ?? true
        let has = !module.entries(on: date).isEmpty
        return Button { module.selectDay(date) } label: {
            VStack(spacing: 1) {
                Text("\(cal.component(.day, from: date))")
                    .font(.system(size: 11, weight: today || selected ? .bold : .medium).monospacedDigit())
                    .foregroundStyle(selected ? .black : (today ? Theme.blue : .white.opacity(inMonth ? 0.9 : 0.3)))
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(selected ? Color.white : .clear))
                Circle().fill(has ? Theme.blue : .clear).frame(width: 3, height: 3)
            }
            .frame(maxWidth: .infinity, minHeight: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(date.bnFormatted(date: .complete, time: .omitted))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: Lists

    private func matches(_ entry: CalendarEntry, _ query: String) -> Bool {
        query.isEmpty || [entry.title, entry.location, entry.notes].contains { $0.localizedStandardContains(query) }
    }

    private func dayList(query: String) -> some View {
        let entries = module.entries(on: module.selectedDay).filter { matches($0, query) }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                if entries.isEmpty { emptyText(query: query) }
                ForEach(entries) { entry in row(entry, on: module.selectedDay) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func weekList(query: String) -> some View {
        let days = (0..<7).compactMap { offset in
            module.week.flatMap { cal.date(byAdding: .day, value: offset, to: $0.start) }
        }
        let groups = days.map { ($0, module.entries(on: $0).filter { matches($0, query) }) }.filter { !$0.1.isEmpty }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                if groups.isEmpty { emptyText(query: query) }
                ForEach(groups, id: \.0) { date, entries in
                    NotchLabel(text: date.bnFormatted(.dateTime.weekday(.wide).month(.abbreviated).day())).padding(.top, 4)
                    ForEach(entries) { entry in row(entry, on: date) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func emptyText(query: String) -> some View {
        Text(!module.loaded ? "Loading…" :
                module.selection?.isEmpty == true ? "No calendars selected. Choose some in Calendar settings." :
                query.isEmpty ? "Nothing scheduled." : "No matching events.")
            .foregroundStyle(Theme.secondary).padding(.top, 6)
    }

    private func row(_ entry: CalendarEntry, on day: Date) -> some View {
        let startsToday = cal.isDate(entry.start, inSameDayAs: day)
        let top = entry.allDay ? (entry.isReminder ? "Due" : "All day") :
            (startsToday ? entry.start.bnFormatted(date: .omitted, time: .shortened) : "Cont.")
        let bottom = (entry.allDay || entry.isReminder) ? "" : entry.end.bnFormatted(date: .omitted, time: .shortened)
        return Button { detail = entry } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(top).font(.system(size: 10, weight: .bold).monospacedDigit()).foregroundStyle(Theme.blue)
                    Text(bottom).font(.system(size: 9).monospacedDigit()).foregroundStyle(Theme.secondary)
                }
                .frame(width: 52, alignment: .leading)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        if entry.isReminder { Image(systemName: "checklist").font(.system(size: 9)).foregroundStyle(Theme.orange) }
                        Text(entry.title).font(.system(size: 11, weight: .bold)).foregroundStyle(.white).lineLimit(1)
                    }
                    if !entry.location.isEmpty {
                        HStack(spacing: 3) {
                            Image(systemName: "mappin").font(.system(size: 8))
                            Text(entry.location).lineLimit(1)
                        }
                        .font(.system(size: 9)).foregroundStyle(Theme.secondary)
                    }
                }
                Spacer(minLength: 4)
                if entry.joinURL != nil { Image(systemName: "video.fill").font(.system(size: 9)).foregroundStyle(Theme.blue) }
                Circle().fill(Color(cgColor: entry.color)).frame(width: 6, height: 6)
            }
            .padding(.vertical, 4).padding(.horizontal, 6)
            .contentShape(Rectangle())
            .opacity(!entry.allDay && entry.end < module.now ? 0.5 : 1)
        }
        .buttonStyle(.plain)
        .notchHelp([entry.title, entry.location].filter { !$0.isEmpty }.joined(separator: "\n"))
        .accessibilityLabel("\(entry.title), \(top)")
    }

    // MARK: Detail

    private func detailPage(_ entry: CalendarEntry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                NotchChip("Back", symbol: "chevron.left") { detail = nil }
                NotchChip(entry.isReminder ? "in Reminders" : "in Calendar", symbol: entry.isReminder ? "checklist" : "calendar") {
                    openApp(entry.isReminder ? "com.apple.reminders" : "com.apple.iCal")
                }
                Spacer()
                if let url = entry.joinURL {
                    NotchPillButton(title: "Join", symbol: "video.fill") { NSWorkspace.shared.open(url) }
                }
            }
            .frame(height: 24)
            ScrollView {
                HStack(alignment: .top, spacing: 24) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(entry.title).font(.system(size: 18, weight: .bold)).foregroundStyle(.white).lineLimit(2)
                        section("Time", symbol: "clock.fill", tint: Theme.blue) {
                            Text(timeText(entry)).font(.system(size: 12, weight: .bold).monospacedDigit())
                            Text(entry.start.bnFormatted(date: .complete, time: .omitted)).font(.system(size: 9))
                                .foregroundStyle(Theme.secondary)
                        }
                        if !entry.notes.isEmpty {
                            section("Notes", symbol: "doc.text", tint: Theme.secondary) {
                                Text(entry.notes).font(.system(size: 10, weight: .medium)).lineLimit(6)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    VStack(alignment: .leading, spacing: 10) {
                        if !entry.location.isEmpty {
                            section("Location", symbol: "mappin.and.ellipse", tint: Theme.red) {
                                Text(entry.location).font(.system(size: 12, weight: .bold)).lineLimit(3)
                            }
                        }
                        section("Calendar", symbol: "calendar", tint: Theme.secondary) {
                            HStack(spacing: 5) {
                                Circle().fill(Color(cgColor: entry.color)).frame(width: 8, height: 8)
                                Text(entry.calendarTitle.isEmpty ? (entry.isReminder ? "Reminders" : "Calendar") : entry.calendarTitle)
                                    .font(.system(size: 12, weight: .bold)).lineLimit(1)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .foregroundStyle(.white)
            }
        }
    }

    private func section<Content: View>(_ label: String, symbol: String, tint: Color,
                                        @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol).font(.system(size: 13)).foregroundStyle(tint).frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                NotchLabel(text: label)
                content()
            }
        }
    }

    private func timeText(_ entry: CalendarEntry) -> String {
        if entry.allDay { return entry.isReminder ? "Due (all day)" : "All day" }
        if entry.isReminder { return entry.start.bnFormatted(date: .omitted, time: .shortened) }
        return "\(entry.start.bnFormatted(date: .omitted, time: .shortened)) – \(entry.end.bnFormatted(date: .omitted, time: .shortened))"
    }

    private func openApp(_ bundleID: String) {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }
}


private struct CalendarWidget: View {
    @ObservedObject var module: CalendarModule
    @Environment(\.dashboardTitlesWidget) private var titled

    var body: some View {
        let events = Array(module.todayNext.prefix(2))
        VStack(alignment: .leading, spacing: 6) {
            if !titled { NotchLabel(text: "Calendar") }
            if events.isEmpty {
                Text(module.hasAccess ? (module.loaded ? "No events today" : "Loading…") : "Calendar access needed")
                    .font(.system(size: 11)).foregroundStyle(Theme.secondary)
            } else {
                ForEach(events) { event in
                    HStack(spacing: 8) {
                        Image(systemName: "calendar").font(.system(size: 12)).foregroundStyle(Theme.secondary)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(event.title).font(.system(size: 12, weight: .bold)).lineLimit(1).notchHelp(event.title)
                            Text(event.allDay ? "All day"
                                 : "\(event.start.bnFormatted(date: .omitted, time: .shortened)) – \(event.end.bnFormatted(date: .omitted, time: .shortened))")
                                .font(.system(size: 10)).foregroundStyle(Theme.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        Circle().fill(Color(cgColor: event.color)).frame(width: 7, height: 7)
                    }
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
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
