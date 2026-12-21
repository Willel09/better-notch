import EventKit
import SwiftUI

fileprivate struct TasksItem: Identifiable, Codable, Sendable {
    let id: String
    let title: String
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
    let preferredHeight: CGFloat = 226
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

private struct TasksNotchView: View {
    @ObservedObject var module: TasksModule
    @State private var draft = ""
    @State private var dueDate = Date()
    @State private var hasDueDate = false
    @State private var showDatePicker = false
    @State private var showTrash = false
    @FocusState private var composerFocused: Bool

    private var editable: Bool { module.ready && (module.listID.isEmpty || module.list?.allowsContentModifications == true) }

    var body: some View {
        NotchCard {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text(showTrash ? "Trash" : module.list?.title ?? "Tasks").fontWeight(.semibold)
                    Spacer()
                    Button(showTrash ? "Back to tasks" : "Trash") { showTrash.toggle() }
                        .controlSize(.small)
                }
                if let error = module.error {
                    Text(error).font(.system(size: 11)).foregroundStyle(.orange).lineLimit(2).help(error)
                    if !module.ready { Button("Retry loading tasks") { module.load() }.controlSize(.small) }
                }
                if showTrash {
                    Text("Deleted tasks are kept for 7 days.").foregroundStyle(Theme.secondary)
                    taskList(module.trash, empty: "Trash is empty.")
                } else if !module.listID.isEmpty && !module.hasReminderAccess {
                    EventKitAccessView(type: .reminder) { module.accessChanged() }
                } else if !module.listID.isEmpty && module.list == nil {
                    Text("Choose an available Reminders list in Tasks settings.").foregroundStyle(Theme.secondary)
                } else {
                    composer
                    Divider()
                    taskList(module.items, empty: module.ready ? "No tasks yet." : "Loading tasks…")
                }
            }
        }
        .font(.system(size: 12))
        .onAppear { if module.composeRequest > 0 { composerFocused = true } }
        .onChange(of: module.composeRequest) {
            showTrash = false
            composerFocused = true
        }
    }

    private var composer: some View {
        HStack(spacing: 7) {
            TextField("Add a task", text: $draft)
                .textFieldStyle(.roundedBorder)
                .focused($composerFocused)
                .onSubmit(add)
            Button {
                showDatePicker.toggle()
            } label: {
                if hasDueDate {
                    Text(dueDate.formatted(.dateTime.month(.abbreviated).day()))
                } else {
                    Label("Due date", systemImage: "calendar").labelStyle(.iconOnly)
                }
            }
            .help("Set a due date")
            .accessibilityLabel("Set a due date")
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
            Button("Add", action: add).disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .controlSize(.small)
        .disabled(!editable || module.busy)
    }

    private func add() {
        module.add(draft, due: hasDueDate ? dueDate : nil) {
            draft = ""
            hasDueDate = false
            composerFocused = true
        }
    }

    private func taskList(_ items: [TasksItem], empty: String) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 5) {
                if items.isEmpty { Text(empty).foregroundStyle(Theme.secondary) }
                ForEach(items) { item in
                    HStack(spacing: 8) {
                        if !showTrash {
                            NotchIconButton(symbol: item.completed ? "checkmark.circle.fill" : "circle",
                                            size: 23, help: item.completed ? "Mark incomplete" : "Complete",
                                            tint: item.completed ? Theme.accent : .white) { module.toggle(item) }
                            .accessibilityLabel(item.completed ? "Mark \(item.title) incomplete" : "Complete \(item.title)")
                            .disabled(!editable)
                        }
                        Text(item.title).strikethrough(item.completed).opacity(item.completed ? 0.55 : 1).lineLimit(1)
                            .help(item.title)
                        Spacer(minLength: 0)
                        if let due = item.dueDate {
                            Text(due.formatted(.dateTime.month(.abbreviated).day()))
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(!item.completed && !showTrash && due < Calendar.current.startOfDay(for: Date())
                                                 ? Color.orange : Theme.secondary)
                                .padding(.horizontal, 6).padding(.vertical, 3)
                                .background(Theme.card, in: Capsule())
                                .accessibilityLabel("Due \(due.formatted(date: .abbreviated, time: .omitted))")
                        }
                        if showTrash {
                            Button("Restore") { module.restore(item) }.controlSize(.small)
                                .accessibilityLabel("Restore \(item.title)")
                        } else {
                            NotchIconButton(symbol: "trash", size: 23, help: "Move to Trash") { module.delete(item) }
                                .accessibilityLabel("Move \(item.title) to Trash")
                                .disabled(!editable)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .disabled(module.busy)
    }
}

private struct TasksWidget: View {
    @ObservedObject var module: TasksModule

    var body: some View {
        let open = module.items.filter { !$0.completed }
        VStack(alignment: .leading, spacing: 4) {
            NotchLabel(text: "Tasks")
            if !module.listID.isEmpty && module.list == nil {
                Text(module.hasReminderAccess ? "List unavailable" : "Reminders access needed")
                    .foregroundStyle(Theme.secondary)
            } else if !module.ready && module.listID.isEmpty {
                Text(module.error == nil ? "Loading tasks…" : "Tasks unavailable").foregroundStyle(Theme.secondary)
            } else {
                Text("\(open.count) open").fontWeight(.semibold)
                ForEach(Array(open.prefix(3))) { item in
                    Text(item.title).foregroundStyle(Theme.secondary).lineLimit(1)
                }
                if open.isEmpty && module.ready { Text("All done").foregroundStyle(Theme.secondary) }
            }
        }
        .font(.system(size: 11))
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
