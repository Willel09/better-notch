import EventKit
import SwiftUI

fileprivate struct TasksItem: Identifiable, Codable, Sendable {
    let id: String
    var title: String
    var due: DateComponents? = nil
    var completed = false
    var deletedAt: Date? = nil
    var reminderList: String? = nil
    var reminderDetails: TasksReminderDetails? = nil

    var dueDate: Date? {
        guard let due else { return nil }
        return (due.calendar ?? Calendar(identifier: .gregorian)).date(from: due)
    }

    init(title: String, due: DateComponents?) {
        id = UUID().uuidString
        self.title = title
        self.due = due
    }

    init(_ reminder: EKReminder, backingUp: Bool = false) {
        id = reminder.calendarItemIdentifier
        title = reminder.title ?? "Untitled Reminder"
        due = reminder.dueDateComponents
        completed = reminder.isCompleted
        reminderList = reminder.calendar.calendarIdentifier
        if backingUp { reminderDetails = TasksReminderDetails(reminder) }
    }
}

@MainActor
final class TasksModule: NotchModule, ObservableObject {
    let id = "tasks"
    let title = "Tasks"
    let symbol = "checklist"
    let category = ModuleCategory.productivity
    let summary = "Quick to-dos in the notch, synced with macOS Reminders."
    let hasNotchTab = true
    var preferredHeight: CGFloat { reportedHeight }
    fileprivate var reportedHeight: CGFloat = 150
    var permissions: [PermissionKind] { listID.isEmpty ? [] : [.reminders] }

    @AppStorage(prefKey("tasks", "reminderList")) fileprivate var listID = "" {
        didSet {
            reminderItems = []
            recentlyCompleted = []
            refreshReminders()
        }
    }
    @Published fileprivate private(set) var hasReminderAccess = false
    @Published fileprivate private(set) var lists: [EKCalendar] = []
    @Published fileprivate private(set) var busy = false
    @Published fileprivate private(set) var ready = false
    @Published fileprivate private(set) var error: String?
    @Published fileprivate private(set) var composeRequest = 0
    fileprivate var handledComposeRequest = 0
    @Published private var saved: [TasksItem] = []
    @Published private var reminderItems: [TasksItem] = []
    private var recentlyCompleted: Set<String> = []
    private var restoredReminders: Set<String> = []
    private var timer: Timer?
    private var observer: NSObjectProtocol?
    private var reminderFetch: Any?
    private var generation = 0
    private var nextPurge = Date.distantPast

    private nonisolated static let retention: TimeInterval = 7 * 24 * 60 * 60

    fileprivate var list: EKCalendar? { lists.first { $0.calendarIdentifier == listID } }
    fileprivate var items: [TasksItem] {
        let visible = listID.isEmpty ? saved.filter { $0.deletedAt == nil } : reminderItems
        return visible.sorted {
            if $0.completed != $1.completed { return !$0.completed }
            return ($0.dueDate ?? .distantFuture) < ($1.dueDate ?? .distantFuture)
        }
    }
    /// Read-only view for other modules (Today, Command Bar).
    struct PublicTask: Identifiable { let id: String; let title: String; let due: Date?; let completed: Bool }
    var publicTasks: [PublicTask] { items.map { PublicTask(id: $0.id, title: $0.title, due: $0.dueDate, completed: $0.completed) } }

    fileprivate var trash: [TasksItem] {
        let now = Date()
        return saved.filter { Self.isInTrash($0, now: now) }
            .sorted { ($0.deletedAt ?? .distantPast) > ($1.deletedAt ?? .distantPast) }
    }

    func start() {
        guard timer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.busy else { return }
                self.refreshReminders()
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        refreshReminders()
        if ready { purgeTrash() } else { load() }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        cancelReminderFetch()
        reminderItems = []
        recentlyCompleted = []
    }

    private func tick() {
        guard timer != nil, !busy else { return }
        if hasReminderAccess != Permissions.isGranted(.reminders) { refreshReminders() }
        if Date() >= nextPurge { purgeTrash() }
    }

    private func cancelReminderFetch() {
        generation += 1
        if let reminderFetch { Permissions.eventStore.cancelFetchRequest(reminderFetch) }
        reminderFetch = nil
    }

    private func refreshReminders() {
        guard timer != nil else { return }
        cancelReminderFetch()
        hasReminderAccess = Permissions.isGranted(.reminders)
        let store = Permissions.eventStore
        lists = hasReminderAccess ? store.calendars(for: .reminder)
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending } : []
        guard let list else {
            reminderItems = []
            return
        }

        let generation = self.generation
        let completedIDs = recentlyCompleted
        let listID = self.listID
        let predicate = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: [list])
        reminderFetch = store.fetchReminders(matching: predicate) { [weak self] reminders in
            let entries = reminders?.map { TasksItem($0) }
            let completed = completedIDs.compactMap { id -> TasksItem? in
                guard let reminder = store.calendarItem(withIdentifier: id) as? EKReminder,
                      reminder.isCompleted, reminder.calendar.calendarIdentifier == listID else { return nil }
                return TasksItem(reminder)
            }
            Task { @MainActor in
                guard let self, self.generation == generation else { return }
                self.reminderFetch = nil
                guard let entries else {
                    self.error = "Couldn’t load this Reminders list."
                    return
                }
                self.error = nil
                self.recentlyCompleted = Set(completed.map(\.id))
                self.reminderItems = entries + completed
            }
        }
    }

    fileprivate func accessChanged() { refreshReminders() }

    fileprivate func load() {
        guard !busy else { return }
        run {
            self.saved = try await Task.detached(priority: .utility) {
                let url = try Self.fileURL()
                do {
                    return try JSONDecoder().decode([TasksItem].self, from: Data(contentsOf: url))
                } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                    return []
                }
            }.value
            self.ready = true
            self.nextPurge = .distantPast
        }
    }

    private nonisolated static func fileURL() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true)
            .appendingPathComponent("BetterNotch", isDirectory: true)
            .appendingPathComponent("tasks.json")
    }

    private func save(_ items: [TasksItem]) async throws {
        try await Task.detached(priority: .utility) {
            let url = try Self.fileURL()
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(items).write(to: url, options: .atomic)
        }.value
        saved = items
    }

    private nonisolated static func isInTrash(_ item: TasksItem, now: Date) -> Bool {
        guard let deleted = item.deletedAt else { return false }
        return now.timeIntervalSince(deleted) < retention
    }

    private func purgeTrash() {
        guard ready, !busy else { return }
        let now = Date()
        let kept = saved.filter { $0.deletedAt == nil || Self.isInTrash($0, now: now) }
        nextPurge = kept.compactMap { $0.deletedAt?.addingTimeInterval(Self.retention) }.min() ?? .distantFuture
        guard kept.count != saved.count else { return }
        run {
            do { try await self.save(kept) }
            catch {
                self.nextPurge = Date().addingTimeInterval(60)
                throw error
            }
        }
    }

    private func run(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        error = nil
        cancelReminderFetch()
        Task {
            do { try await operation() }
            catch { self.error = error.localizedDescription }
            busy = false
            refreshReminders()
        }
    }

    fileprivate func add(_ title: String, due: Date?, completion: @escaping @MainActor () -> Void) {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ready, !title.isEmpty else { return }
        let item = TasksItem(title: title, due: due.map {
            Calendar(identifier: .gregorian).dateComponents([.calendar, .year, .month, .day], from: $0)
        })
        let target = listID
        run {
            if target.isEmpty {
                try await self.save(self.saved + [item])
            } else {
                let store = Permissions.eventStore
                try await Task.detached(priority: .userInitiated) {
                    try Self.createReminder(item, listID: target, store: store)
                }.value
            }
            completion()
        }
    }

    fileprivate func toggle(_ item: TasksItem) {
        run {
            if let listID = item.reminderList {
                let store = Permissions.eventStore
                try await Task.detached(priority: .userInitiated) {
                    let reminder = try Self.reminder(item.id, listID: listID, store: store)
                    reminder.isCompleted = !item.completed
                    try store.save(reminder, commit: true)
                }.value
                if item.completed { self.recentlyCompleted.remove(item.id) }
                else { self.recentlyCompleted.insert(item.id) }
            } else if let index = self.saved.firstIndex(where: { $0.id == item.id }) {
                var updated = self.saved
                updated[index].completed.toggle()
                try await self.save(updated)
            }
        }
    }

    /// Completes an open task by id (used by the Focus Timer's "Mark done").
    func markDone(taskID: String) {
        if let item = items.first(where: { $0.id == taskID && !$0.completed }) { toggle(item) }
    }

    fileprivate func rename(_ item: TasksItem, to newTitle: String) {
        let newTitle = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newTitle.isEmpty, newTitle != item.title else { return }
        run {
            if let listID = item.reminderList {
                let store = Permissions.eventStore
                try await Task.detached(priority: .userInitiated) {
                    let reminder = try Self.reminder(item.id, listID: listID, store: store)
                    reminder.title = newTitle
                    try store.save(reminder, commit: true)
                }.value
            } else if let index = self.saved.firstIndex(where: { $0.id == item.id }) {
                var updated = self.saved
                updated[index].title = newTitle
                try await self.save(updated)
            }
        }
    }

    fileprivate func delete(_ item: TasksItem) {
        run {
            let previous = self.saved
            if let listID = item.reminderList {
                let store = Permissions.eventStore
                let (snapshot, lastModified) = try await Task.detached(priority: .userInitiated) {
                    let reminder = try Self.reminder(item.id, listID: listID, store: store)
                    return (TasksItem(reminder, backingUp: true), reminder.lastModifiedDate)
                }.value
                var deleted = snapshot
                deleted.deletedAt = Date()
                // Persist the recovery copy before removing the reminder.
                try await self.save(previous.filter { $0.id != item.id || $0.reminderList != listID } + [deleted])
                do {
                    try await Task.detached(priority: .userInitiated) {
                        let reminder = try Self.reminder(item.id, listID: listID, store: store)
                        guard reminder.lastModifiedDate == lastModified else { throw TasksReminderError.changedReminder }
                        try store.remove(reminder, commit: true)
                    }.value
                } catch {
                    try await self.save(previous)
                    throw error
                }
                self.recentlyCompleted.remove(item.id)
            } else if let index = previous.firstIndex(where: { $0.id == item.id }) {
                var updated = previous
                updated[index].deletedAt = Date()
                try await self.save(updated)
            }
            self.nextPurge = .distantPast
        }
    }

    fileprivate func restore(_ item: TasksItem) {
        guard Self.isInTrash(item, now: Date()) else { return }
        run {
            let withoutItem = self.saved.filter { $0.id != item.id || $0.reminderList != item.reminderList }
            if let listID = item.reminderList {
                if !self.restoredReminders.contains(item.id) {
                    let store = Permissions.eventStore
                    try await Task.detached(priority: .userInitiated) {
                        // A deletion interrupted after the backup write can leave the original intact.
                        if let original = store.calendarItem(withIdentifier: item.id) as? EKReminder,
                           original.calendar.calendarIdentifier == listID { return }
                        try Self.createReminder(item, listID: listID, store: store)
                    }.value
                    self.restoredReminders.insert(item.id)
                }
                try await self.save(withoutItem)
                self.restoredReminders.remove(item.id)
            } else {
                var restored = item
                restored.deletedAt = nil
                try await self.save(withoutItem + [restored])
            }
        }
    }

    private nonisolated static func reminder(_ id: String, listID: String, store: EKEventStore) throws -> EKReminder {
        guard let reminder = store.calendarItem(withIdentifier: id) as? EKReminder,
              reminder.calendar.calendarIdentifier == listID else {
            throw TasksReminderError.missingReminder
        }
        return reminder
    }

    private nonisolated static func createReminder(_ item: TasksItem, listID: String, store: EKEventStore) throws {
        guard let list = store.calendar(withIdentifier: listID), list.allowsContentModifications else {
            throw TasksReminderError.unavailableList
        }
        let reminder = EKReminder(eventStore: store)
        reminder.calendar = list
        reminder.title = item.title
        reminder.dueDateComponents = item.due
        reminder.isCompleted = item.completed
        item.reminderDetails?.apply(to: reminder)
        try store.save(reminder, commit: true)
    }

    func notchView() -> AnyView { AnyView(TasksNotchView(module: self)) }
    func widgetView() -> AnyView? { AnyView(TasksWidget(module: self)) }
    func settingsView() -> AnyView? { AnyView(TasksSettings(module: self)) }

    func quickActions() -> [QuickAction] {
        [QuickAction(id: "tasks.new", title: "New task", symbol: "plus.circle", keywords: ["todo", "reminder"]) { [weak self] in
            self?.composeRequest += 1
            Notch.open(tab: "tasks")
        }]
    }
}

private enum TasksReminderError: LocalizedError {
    case missingReminder, changedReminder, unavailableList

    var errorDescription: String? {
        switch self {
        case .missingReminder: "This reminder is no longer in the selected list."
        case .changedReminder: "This reminder was edited during deletion. Try again."
        case .unavailableList: "The original Reminders list is unavailable or read-only."
        }
    }
}

private enum TasksScope: String, CaseIterable {
    case all = "All", active = "Active", done = "Done", trash = "Trash"
    var symbol: String {
        switch self {
        case .all: "tray.full"
        case .active: "circle"
        case .done: "checkmark.circle"
        case .trash: "trash"
        }
    }
}

private enum TasksDueFilter: String, CaseIterable {
    case day = "Day", overdue = "Overdue", upcoming = "Upcoming", noDate = "No date", all = "All"
}

private struct TasksNotchView: View {
    @ObservedObject var module: TasksModule
    @State private var scope = TasksScope.active
    @State private var filter = TasksDueFilter.all
    @State private var search = ""
    @State private var searching = false
    @State private var adding = false
    @State private var draft = ""
    @State private var dueDate = Date()
    @State private var hasDueDate = false
    @State private var showDatePicker = false
    @State private var editingID: String?
    @State private var editText = ""
    @FocusState private var composerFocused: Bool
    @FocusState private var searchFocused: Bool
    @FocusState private var editFocused: Bool

    private var editable: Bool { module.ready && (module.listID.isEmpty || module.list?.allowsContentModifications == true) }
    private var cal: Calendar { Calendar.autoupdatingCurrent }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            if let error = module.error {
                HStack(spacing: 8) {
                    Text(error).font(.system(size: 10)).foregroundStyle(Theme.orange).lineLimit(2).notchHelp(error)
                    if !module.ready { NotchChip("Retry") { module.load() } }
                }
            }
            if !module.listID.isEmpty && !module.hasReminderAccess {
                EventKitAccessView(type: .reminder, compact: true) { module.accessChanged() }
            } else if !module.listID.isEmpty && module.list == nil {
                Text("Choose an available Reminders list in Tasks settings.").foregroundStyle(Theme.secondary)
                    .font(.system(size: 11))
            } else {
                HStack(alignment: .top, spacing: 10) {
                    if showSidebar {
                        sidebar.frame(width: 92)
                        NotchVDivider()
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        if adding && scope != .trash { composer }
                        if scope == .trash {
                            Text("Deleted tasks are kept for 7 days.").font(.system(size: 9)).foregroundStyle(Theme.secondary)
                        } else {
                            filterChips
                        }
                        taskList
                    }
                }
                .frame(maxHeight: .infinity, alignment: .top)
            }
        }
        .font(.system(size: 11))
        .onAppear { reportHeight() }
        .onChange(of: heightKey) { reportHeight() }
        .onAppear {
            if module.composeRequest > module.handledComposeRequest {
                module.handledComposeRequest = module.composeRequest
                startAdding()
            }
        }
        .onChange(of: module.composeRequest) {
            module.handledComposeRequest = module.composeRequest
            scope = scope == .trash ? .active : scope
            startAdding()
        }
    }

    // MARK: Header

    private var showSidebar: Bool { !(module.items.isEmpty && module.trash.isEmpty) || scope == .trash }

    private var heightKey: Int {
        var h = Hasher()
        h.combine(visible.count); h.combine(showSidebar); h.combine(adding); h.combine(scope)
        h.combine(module.error != nil); h.combine(module.hasReminderAccess); h.combine(module.list == nil)
        h.combine(module.listID.isEmpty)
        return h.finalize()
    }

    private func reportHeight() {
        var h: CGFloat
        if !module.listID.isEmpty && !module.hasReminderAccess { h = 100 }
        else if !module.listID.isEmpty && module.list == nil { h = 76 }
        else {
            let rows = CGFloat(min(visible.count, 6))
            let list = (scope == .trash ? 14 : 24) + 6 + (adding && scope != .trash ? 30 : 0)
                + (visible.isEmpty ? 24 : rows * 38)
            h = 32 + (showSidebar ? max(140, list) : list) + 10
            if module.error != nil { h += 24 }
        }
        h = min(max(h, 90), 254)
        guard abs(h - module.reportedHeight) > 0.5 else { return }
        module.reportedHeight = h
        NotificationCenter.default.post(name: .notchTabContentChanged, object: module.id)
    }

    private var activeCount: Int { module.items.filter { !$0.completed }.count }

    private var header: some View {
        NotchHeader("Todo List", subtitle: "\(activeCount) active task\(activeCount == 1 ? "" : "s")") {
            if let list = module.list { NotchChip(list.title, symbol: "list.bullet") }
        } trailing: {
            if searching {
                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass").font(.system(size: 9)).foregroundStyle(Theme.secondary)
                    TextField("Search tasks", text: $search).textFieldStyle(.plain).font(.system(size: 10))
                        .focused($searchFocused).frame(width: 120)
                        .accessibilityLabel("Search tasks")
                }
                .padding(.horizontal, 8).frame(height: 22)
                .background(Capsule().fill(Theme.card))
            }
            NotchIconButton(symbol: "magnifyingglass", size: 22, help: "Search", tint: searching ? Theme.blue : .white) {
                searching.toggle()
                if searching { searchFocused = true } else { search = "" }
            }
            NotchIconButton(symbol: "plus", size: 22, help: "Add task", tint: adding ? Theme.blue : .white) {
                if adding { adding = false } else { startAdding() }
            }
            .disabled(!editable || module.busy)
        }
    }

    private func startAdding() {
        if scope == .trash { scope = .active }
        adding = true
        composerFocused = true
    }

    // MARK: Sidebar

    private func count(_ scope: TasksScope) -> Int {
        switch scope {
        case .all: module.items.count
        case .active: activeCount
        case .done: module.items.filter(\.completed).count
        case .trash: module.trash.count
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(TasksScope.allCases, id: \.self) { item in
                Button { scope = item } label: {
                    HStack(spacing: 7) {
                        Image(systemName: item.symbol).font(.system(size: 12)).frame(width: 16)
                            .foregroundStyle(scope == item ? Theme.blue : Theme.secondary)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(item.rawValue).font(.system(size: 11, weight: .bold))
                            Text("\(count(item)) items").font(.system(size: 8)).foregroundStyle(Theme.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 6).padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(scope == item ? Theme.card : .clear))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(item.rawValue), \(count(item)) items")
                .accessibilityAddTraits(scope == item ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: Filters

    private func scoped() -> [TasksItem] {
        switch scope {
        case .all: module.items
        case .active: module.items.filter { !$0.completed }
        case .done: module.items.filter(\.completed)
        case .trash: module.trash
        }
    }

    private func matches(_ item: TasksItem, _ filter: TasksDueFilter) -> Bool {
        let startOfToday = cal.startOfDay(for: Date())
        let due = item.dueDate
        switch filter {
        case .all: return true
        case .noDate: return due == nil
        case .day: return due.map { cal.isDateInToday($0) } ?? false
        case .overdue: return due.map { $0 < startOfToday && !item.completed } ?? false
        case .upcoming:
            guard let due, let tomorrow = cal.date(byAdding: .day, value: 1, to: startOfToday) else { return false }
            return due >= tomorrow
        }
    }

    private var filterChips: some View {
        let base = scoped()
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                ForEach(TasksDueFilter.allCases, id: \.self) { value in
                    let n = base.filter { matches($0, value) }.count
                    NotchChip(n > 0 || value == .all ? "\(value.rawValue) \(n)" : value.rawValue, selected: filter == value) {
                        filter = value
                    }
                }
            }
        }
    }

    private var visible: [TasksItem] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return scoped().filter { scope == .trash || matches($0, filter) }
            .filter { query.isEmpty || $0.title.localizedStandardContains(query) }
    }

    // MARK: Composer

    private var composer: some View {
        HStack(spacing: 6) {
            TextField("Add a task", text: $draft)
                .textFieldStyle(.plain).font(.system(size: 11))
                .padding(.horizontal, 10).frame(height: 24)
                .background(Capsule().fill(Theme.card))
                .focused($composerFocused)
                .onSubmit(add)
            NotchChip(hasDueDate ? dueDate.bnFormatted(.dateTime.month(.abbreviated).day()) : "Due date", symbol: "calendar") {
                showDatePicker.toggle()
            }
            .popover(isPresented: $showDatePicker) {
                VStack(alignment: .leading, spacing: 10) {
                    DatePicker("Due date", selection: $dueDate, displayedComponents: .date)
                        .datePickerStyle(.graphical)
                    HStack {
                        Button("No due date") { hasDueDate = false; showDatePicker = false }
                        Spacer()
                        Button("Set date") { hasDueDate = true; showDatePicker = false }
                            .keyboardShortcut(.defaultAction)
                    }
                }
                .padding()
                .frame(width: 235)
            }
            NotchPillButton(title: "Add", action: add)
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .disabled(!editable || module.busy)
    }

    private func add() {
        module.add(draft, due: hasDueDate ? dueDate : nil) {
            draft = ""
            hasDueDate = false
            composerFocused = true
        }
    }

    // MARK: List

    private var taskList: some View {
        let items = visible
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                if items.isEmpty {
                    Text(!module.ready ? "Loading tasks…" : scope == .trash ? "Trash is empty." : "No tasks — add one")
                        .foregroundStyle(Theme.secondary).padding(.top, 6)
                }
                ForEach(items) { item in row(item) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .disabled(module.busy)
    }

    private func timeText(_ item: TasksItem) -> String {
        guard let due = item.dueDate else { return "" }
        if item.due?.hour != nil { return due.bnFormatted(date: .omitted, time: .shortened) }
        return due.bnFormatted(.dateTime.month(.abbreviated).day())
    }

    private func dueLine(_ item: TasksItem) -> String {
        guard let due = item.dueDate else { return "No due date" }
        if item.due?.hour != nil { return "Due \(due.bnFormatted(.dateTime.month(.abbreviated).day().hour().minute()))" }
        return "Due \(due.bnFormatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()))"
    }

    private func row(_ item: TasksItem) -> some View {
        let overdue = !item.completed && scope != .trash && (item.dueDate.map { $0 < cal.startOfDay(for: Date()) } ?? false)
        return HStack(spacing: 8) {
            Circle().fill(overdue ? Theme.orange : Theme.blue).frame(width: 5, height: 5)
            Text(timeText(item)).font(.system(size: 9).monospacedDigit()).foregroundStyle(Theme.secondary)
                .frame(width: 44, alignment: .leading).lineLimit(1)
            VStack(alignment: .leading, spacing: 1) {
                if editingID == item.id {
                    TextField("Task", text: $editText).textFieldStyle(.plain)
                        .font(.system(size: 11, weight: .bold)).focused($editFocused)
                        .onSubmit { commitEdit(item) }
                        .onExitCommand { editingID = nil }
                } else {
                    Text(item.title).font(.system(size: 11, weight: .bold)).strikethrough(item.completed)
                        .lineLimit(1).notchHelp(item.title)
                }
                Text(dueLine(item)).font(.system(size: 9)).foregroundStyle(overdue ? Theme.orange : Theme.secondary).lineLimit(1)
            }
            .opacity(item.completed ? 0.55 : 1)
            Spacer(minLength: 4)
            if scope == .trash {
                NotchPillButton(title: "Restore", prominent: false) { module.restore(item) }
                    .accessibilityLabel("Restore \(item.title)")
            } else {
                NotchIconButton(symbol: item.completed ? "checkmark.circle.fill" : "circle", size: 22,
                                help: item.completed ? "Mark \(item.title) incomplete" : "Complete \(item.title)",
                                tint: item.completed ? Theme.blue : .white) { module.toggle(item) }
                    .disabled(!editable)
                NotchIconButton(symbol: editingID == item.id ? "checkmark" : "pencil", size: 22, help: "Edit \(item.title)") {
                    if editingID == item.id { commitEdit(item) } else {
                        editText = item.title
                        editingID = item.id
                        editFocused = true
                    }
                }
                .disabled(!editable)
                NotchIconButton(symbol: "trash", size: 22, help: "Move \(item.title) to Trash") { module.delete(item) }
                    .disabled(!editable)
            }
        }
        .padding(.vertical, 3)
    }

    private func commitEdit(_ item: TasksItem) {
        module.rename(item, to: editText)
        editingID = nil
    }
}

private struct TasksWidget: View {
    @ObservedObject var module: TasksModule
    @Environment(\.dashboardTitlesWidget) private var titled

    private func dueText(_ item: TasksItem) -> String {
        guard let due = item.dueDate else { return "No due date" }
        let day = due.bnFormatted(.dateTime.day().month(.abbreviated))
        return item.due?.hour != nil ? "\(day) at \(due.bnFormatted(date: .omitted, time: .shortened))" : day
    }

    var body: some View {
        let open = module.items.filter { !$0.completed }
        VStack(alignment: .leading, spacing: 6) {
            if !titled { NotchLabel(text: "Tasks") }
            if !module.listID.isEmpty && module.list == nil {
                Text(module.hasReminderAccess ? "List unavailable" : "Reminders access needed")
                    .font(.system(size: 11)).foregroundStyle(Theme.secondary)
            } else if !module.ready && module.listID.isEmpty {
                Text(module.error == nil ? "Loading tasks…" : "Tasks unavailable")
                    .font(.system(size: 11)).foregroundStyle(Theme.secondary)
            } else if open.isEmpty {
                Text("All tasks done").font(.system(size: 11)).foregroundStyle(Theme.secondary)
            } else {
                ForEach(Array(open.prefix(2))) { item in
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle").font(.system(size: 12)).foregroundStyle(Theme.secondary)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.title).font(.system(size: 12, weight: .bold)).lineLimit(1).notchHelp(item.title)
                            Text(dueText(item)).font(.system(size: 10)).foregroundStyle(Theme.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        Button { module.toggle(item) } label: {
                            Image(systemName: "circle").font(.system(size: 16)).foregroundStyle(Theme.secondary)
                                .frame(width: 22, height: 22).contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .disabled(module.busy || (!module.listID.isEmpty && module.list?.allowsContentModifications != true))
                        .accessibilityLabel("Complete \(item.title)")
                    }
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

private struct TasksSettings: View {
    @ObservedObject var module: TasksModule

    var body: some View {
        Form {
            Section("Task source") {
                Picker("Reminders list", selection: $module.listID) {
                    Text("Local tasks").tag("")
                    if !module.listID.isEmpty && module.list == nil {
                        Text("Unavailable list").tag(module.listID)
                    }
                    ForEach(module.lists, id: \.calendarIdentifier) { list in
                        Text(list.allowsContentModifications ? list.title : "\(list.title) (read-only)")
                            .tag(list.calendarIdentifier)
                    }
                }
                .disabled(module.busy)
                Text("Choose a Reminders list to edit it from the notch. Local tasks stay on this Mac.")
                    .foregroundStyle(.secondary)
                if !module.hasReminderAccess {
                    EventKitAccessView(type: .reminder, compact: true) { module.accessChanged() }
                }
            }
        }
        .formStyle(.grouped)
    }
}
