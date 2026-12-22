import AppKit
import CoreGraphics
import SwiftUI

private struct WellbeingDay: Codable {
    var breaks = 0
    var water = 0
    var mindfulSeconds = 0.0

    static func breathingCredit(from start: Date, until end: Date, calendar: Calendar) -> [(date: Date, seconds: TimeInterval)] {
        var from = start
        var slices: [(Date, TimeInterval)] = []
        while from < end, let day = calendar.dateInterval(of: .day, for: from) {
            let until = min(day.end, end)
            guard until > from else { break }
            slices.append((from, until.timeIntervalSince(from)))
            from = until
        }
        return slices
    }
}

private enum WellbeingReminder: Equatable {
    case breakPrompt, takingBreak(Date), eyePrompt, eyes(Date), stretch(Int, Date), bedtime(Date)
}

private enum WellbeingGoal: String, CaseIterable {
    case breaks = "Breaks"
    case water = "Water"
    case mindful = "Mindful min"

    func value(in day: WellbeingDay) -> Int {
        switch self {
        case .breaks: day.breaks
        case .water: day.water
        case .mindful: Int(min(1_500, max(0, day.mindfulSeconds / 60)))
        }
    }

    func progress(in day: WellbeingDay) -> Double {
        self == .mindful ? min(1_500, max(0, day.mindfulSeconds / 60)) : Double(value(in: day))
    }

    var historyLabel: String {
        switch self {
        case .breaks: "Breaks"
        case .water: "Glasses"
        case .mindful: "Minutes"
        }
    }

    var historySymbol: String {
        switch self {
        case .breaks: "figure.walk"
        case .water: "drop.fill"
        case .mindful: "brain.head.profile"
        }
    }

    var color: Color {
        switch self {
        case .breaks: Theme.green
        case .water: Theme.blue
        case .mindful: Theme.purple
        }
    }
}

private struct WellbeingStretch {
    let title: String
    let instruction: String

    static let sequence = [
        Self(title: "Shoulder rolls", instruction: "Slowly roll your shoulders up, back, and down."),
        Self(title: "Look left", instruction: "Gently turn your head left. Keep your shoulders relaxed."),
        Self(title: "Look right", instruction: "Gently turn your head right. Keep your shoulders relaxed."),
        Self(title: "Reach upward", instruction: "Gently reach both hands up, then lower your arms.")
    ]
}

@MainActor
final class WellbeingModule: NotchModule, ObservableObject {
    let id = "wellbeing", title = "Wellbeing", symbol = "heart.fill", category = ModuleCategory.productivity
    let summary = "Take breaks, stretch, wind down and follow your daily goals."
    let hasNotchTab = true
    /// Fixed layout (goals · history · breathing); sized to the tallest column.
    var preferredHeight: CGFloat { 172 }

    @AppStorage(prefKey("wellbeing", "breakGoal")) fileprivate var breakGoal = 8 { didSet { objectWillChange.send() } }
    @AppStorage(prefKey("wellbeing", "waterGoal")) fileprivate var waterGoal = 8 { didSet { objectWillChange.send() } }
    @AppStorage(prefKey("wellbeing", "mindfulGoal")) fileprivate var mindfulGoal = 10 { didSet { objectWillChange.send() } }
    @AppStorage(prefKey("wellbeing", "interval")) fileprivate var interval = 50 {
        didSet { resetBreakPrompt() }
    }
    @AppStorage(prefKey("wellbeing", "breakReminders")) fileprivate var breakReminders = true {
        didSet { resetBreakPrompt() }
    }
    @AppStorage(prefKey("wellbeing", "eyeRest")) fileprivate var eyeRest = false {
        didSet { resetEyePrompt() }
    }
    @AppStorage(prefKey("wellbeing", "eyeInterval")) fileprivate var eyeInterval = 20 {
        didSet { resetEyePrompt() }
    }
    @AppStorage(prefKey("wellbeing", "snoozeMinutes")) fileprivate var snoozeMinutes = 10 {
        didSet { objectWillChange.send() }
    }
    @AppStorage(prefKey("wellbeing", "bedtimeEnabled")) fileprivate var bedtimeEnabled = false {
        didSet { resetBedtimePrompt() }
    }
    @AppStorage(prefKey("wellbeing", "bedtimeMinute")) fileprivate var bedtimeMinute = 22 * 60 + 30 {
        didSet { resetBedtimePrompt() }
    }
    @AppStorage(prefKey("wellbeing", "bedtimeResolvedDay")) private var bedtimeResolvedDay = ""
    @AppStorage(prefKey("wellbeing", "bedtimeSnoozedUntil")) private var bedtimeSnoozedUntil = 0.0
    @AppStorage(prefKey("wellbeing", "dailyProgress")) private var dailyProgress = Data()
    @Published fileprivate private(set) var progress = WellbeingDay()
    @Published fileprivate private(set) var breathStart: TimeInterval?
    @Published fileprivate private(set) var reminder: WellbeingReminder?
    @Published fileprivate private(set) var remaining = 0

    private var days: [String: WellbeingDay] = [:]
    private var currentDay = ""
    private var timer: Timer?
    private var running = false
    private var workspaceObservers: [NSObjectProtocol] = []
    private var calendarObservers: [NSObjectProtocol] = []
    @Published private var locked = false
    @Published private var suspendedBy: Set<Notification.Name> = []
    private var lastTick = 0.0
    private var lastIdle: TimeInterval?
    private var lastBreathCredit = 0.0
    private var unsavedBreath = 0.0
    private var breakActive = 0.0
    private var eyeActive = 0.0
    private var breakSnoozedUntil: Date?
    private var eyeSnoozedUntil: Date?

    private var isSuspended: Bool { locked || !suspendedBy.isEmpty }

    func start() {
        guard !running else { return }
        running = true
        days = (try? JSONDecoder().decode([String: WellbeingDay].self, from: dailyProgress)) ?? [:]
        trimHistory()
        currentDay = ""
        importLegacyProgress()
        refreshDay()
        locked = (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
        let distributed = DistributedNotificationCenter.default()
        distributed.addObserver(self, selector: #selector(lock(_:)), name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        distributed.addObserver(self, selector: #selector(unlock(_:)), name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
        let workspace = NSWorkspace.shared.notificationCenter
        let suspensionEvents = [
            (NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification),
            (NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification),
            (NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification)
        ]
        for (suspend, resume) in suspensionEvents {
            workspaceObservers.append(workspace.addObserver(forName: suspend, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.suspendedBy.insert(suspend)
                    self?.pause()
                }
            })
            workspaceObservers.append(workspace.addObserver(forName: resume, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.suspendedBy.remove(suspend)
                    self?.resume()
                }
            })
        }
        for event in [Notification.Name.NSCalendarDayChanged, .NSSystemTimeZoneDidChange, .NSSystemClockDidChange] {
            calendarObservers.append(NotificationCenter.default.addObserver(forName: event, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            })
        }
        resume()
    }

    func stop() {
        running = false
        stopBreathing()
        timer?.invalidate()
        timer = nil
        DistributedNotificationCenter.default().removeObserver(self)
        workspaceObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        workspaceObservers.removeAll()
        calendarObservers.forEach { NotificationCenter.default.removeObserver($0) }
        calendarObservers.removeAll()
        setReminder(nil)
        resetUsage()
        breakSnoozedUntil = nil
        eyeSnoozedUntil = nil
        suspendedBy.removeAll()
        locked = false
    }

    @objc private func lock(_ notification: Notification) {
        locked = true
        pause()
    }

    @objc private func unlock(_ notification: Notification) {
        locked = false
        resume()
    }

    private func resume() {
        lastTick = ProcessInfo.processInfo.systemUptime
        lastIdle = nil
        tick()
    }

    private func scheduleTick() {
        timer?.invalidate()
        timer = nil
        guard running, !isSuspended else { return }
        let delay: TimeInterval
        switch reminder {
        case .takingBreak, .eyes, .stretch: delay = 1
        default:
            if breathStart != nil { delay = 1 }
            else if breakReminders || eyeRest { delay = 5 }
            else if bedtimeEnabled { delay = 15 }
            else { return }
        }
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer.tolerance = delay == 1 ? 0.1 : 0.5
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func pause() {
        stopBreathing()
        resetUsage()
        // A running break can finish while the user is away; prompts should not remain visible.
        if case .takingBreak = reminder {
            NotchOverlay.shared.dismiss(id: id)
            scheduleTick()
        } else {
            setReminder(nil)
        }
    }

    private func dayKey(for date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    private func importLegacyProgress() {
        let defaults = UserDefaults.standard
        let keys = ["breaks", "water", "mindful"].map { prefKey(id, $0) }
        guard keys.contains(where: { defaults.object(forKey: $0) != nil }) else { return }
        let today = dayKey(for: .now)
        if days[today] == nil {
            days[today] = WellbeingDay(breaks: max(0, defaults.integer(forKey: keys[0])),
                                      water: max(0, defaults.integer(forKey: keys[1])),
                                      mindfulSeconds: Double(max(0, defaults.integer(forKey: keys[2]))) * 60)
            saveProgress()
        }
        keys.forEach { defaults.removeObject(forKey: $0) }
    }

    private func refreshDay(at date: Date = .now) {
        let today = dayKey(for: date)
        guard today != currentDay else { return }
        currentDay = today
        progress = days[today] ?? WellbeingDay()
    }

    private func saveProgress() {
        trimHistory()
        if let data = try? JSONEncoder().encode(days) { dailyProgress = data }
        unsavedBreath = 0
    }

    private func trimHistory() {
        guard days.count > 366 else { return }
        for key in days.keys.sorted().dropLast(366) { days.removeValue(forKey: key) }
    }

    fileprivate func addWater(_ change: Int) {
        guard running else { return }
        refreshDay()
        progress.water = max(0, min(progress.water, Int.max - 1) + change)
        days[currentDay] = progress
        saveProgress()
    }

    fileprivate func toggleBreathing() {
        if breathStart != nil {
            stopBreathing()
        } else {
            guard running, !isSuspended, reminder == nil else { return }
            let now = ProcessInfo.processInfo.systemUptime
            lastBreathCredit = now
            breathStart = now
            scheduleTick()
        }
    }

    fileprivate func stopBreathing() {
        guard breathStart != nil else { return }
        creditBreathing(until: ProcessInfo.processInfo.systemUptime, date: .now)
        breathStart = nil
        if unsavedBreath > 0 { saveProgress() }
        lastTick = ProcessInfo.processInfo.systemUptime
        scheduleTick()
    }

    private func creditBreathing(until uptime: TimeInterval, date: Date) {
        guard breathStart != nil else { return }
        let elapsed = max(0, uptime - lastBreathCredit)
        lastBreathCredit = uptime
        refreshDay(at: date)
        let slices = WellbeingDay.breathingCredit(from: date.addingTimeInterval(-elapsed), until: date,
                                                   calendar: .autoupdatingCurrent)
        for slice in slices {
            days[dayKey(for: slice.date), default: WellbeingDay()].mindfulSeconds += slice.seconds
        }
        progress = days[currentDay] ?? WellbeingDay()
        unsavedBreath += elapsed
        if unsavedBreath >= 10 { saveProgress() }
    }

    private func resetUsage() {
        breakActive = 0
        eyeActive = 0
    }

    private func resetBreakPrompt() {
        breakActive = 0
        breakSnoozedUntil = nil
        if reminder == .breakPrompt { setReminder(nil) }
        scheduleTick()
        objectWillChange.send()
    }

    private func resetEyePrompt() {
        eyeActive = 0
        eyeSnoozedUntil = nil
        if reminder == .eyePrompt { setReminder(nil) }
        if !eyeRest, case .eyes = reminder { setReminder(nil) }
        scheduleTick()
        objectWillChange.send()
    }

    private func resetBedtimePrompt() {
        bedtimeSnoozedUntil = 0
        if case .bedtime = reminder { setReminder(nil) }
        scheduleTick()
        objectWillChange.send()
    }

    private func dueBedtime(at date: Date) -> Date? {
        guard bedtimeEnabled else { return nil }
        let calendar = Calendar.autoupdatingCurrent
        let minute = min(max(bedtimeMinute, 0), 1439)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: date) ?? date
        for day in [date, yesterday] {
            guard let bedtime = calendar.date(bySettingHour: minute / 60, minute: minute % 60, second: 0, of: day),
                  calendar.isDate(bedtime, inSameDayAs: day), bedtime <= date else { continue }
            guard dayKey(for: bedtime) != bedtimeResolvedDay else { return nil }
            let snooze = Date(timeIntervalSince1970: bedtimeSnoozedUntil)
            let earliest = max(bedtime, snooze)
            let latest = max(bedtime.addingTimeInterval(3600), snooze.addingTimeInterval(600))
            return date >= earliest && date < latest ? bedtime : nil
        }
        return nil
    }

    private func tick() {
        guard running else { return }
        defer { scheduleTick() }
        let date = Date()
        let uptime = ProcessInfo.processInfo.systemUptime
        let elapsed = min(10, max(0, uptime - lastTick))
        lastTick = uptime
        refreshDay(at: date)
        guard !isSuspended else { return }
        creditBreathing(until: uptime, date: date)
        if let reminder {
            switch reminder {
            case .breakPrompt, .eyePrompt:
                // Other modules can replace the overlay. Make the reminder eligible again.
                if NotchOverlay.shared.item?.id != id {
                    setReminder(nil)
                }
            case .bedtime(let bedtime):
                if NotchOverlay.shared.item?.id != id || dueBedtime(at: date) != bedtime {
                    setReminder(nil)
                }
            case .takingBreak(let end):
                updateCountdown(end: end, now: date)
                if remaining == 0 {
                    completeBreak(at: end)
                } else if NotchOverlay.shared.item == nil {
                    showOverlay()
                }
            case .eyes(let end):
                updateCountdown(end: end, now: date)
                if remaining == 0 || NotchOverlay.shared.item?.id != id { endEyeRest(snooze: false) }
            case .stretch(let step, let end):
                if NotchOverlay.shared.item?.id != id {
                    setReminder(nil)
                } else {
                    updateCountdown(end: end, now: date)
                    if remaining == 0 {
                        if step + 1 == WellbeingStretch.sequence.count {
                            completeBreak(at: end)
                        } else {
                            setReminder(.stretch(step + 1, date.addingTimeInterval(20)))
                        }
                    }
                }
            }
            return
        }
        guard breathStart == nil, breakReminders || eyeRest || bedtimeEnabled else { return }
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        let active = lastIdle.map { $0 > 120 ? min(elapsed, idle) : elapsed } ?? elapsed
        lastIdle = idle
        if idle > 120 {
            resetUsage()
        } else {
            if breakReminders && breakSnoozedUntil == nil { breakActive += active }
            if eyeRest && eyeSnoozedUntil == nil { eyeActive += active }
        }
        guard NotchOverlay.shared.item == nil else { return }
        if let bedtime = dueBedtime(at: date) {
            setReminder(.bedtime(bedtime))
        } else if idle > 120 {
            return
        } else if breakReminders, breakSnoozedUntil.map({ date >= $0 }) ?? (breakActive >= Double(interval) * 60) {
            setReminder(.breakPrompt)
        } else if eyeRest, eyeSnoozedUntil.map({ date >= $0 }) ?? (eyeActive >= Double(eyeInterval) * 60) {
            setReminder(.eyePrompt)
        }
    }

    private func updateCountdown(end: Date, now: Date) {
        let count = Int(ceil(min(300, max(0, end.timeIntervalSince(now)))))
        if remaining != count { remaining = count }
    }

    private func setReminder(_ reminder: WellbeingReminder?) {
        defer { scheduleTick() }
        self.reminder = reminder
        guard let reminder else {
            remaining = 0
            lastTick = ProcessInfo.processInfo.systemUptime
            NotchOverlay.shared.dismiss(id: id)
            return
        }
        switch reminder {
        case .breakPrompt, .eyePrompt, .bedtime: remaining = 0
        case .takingBreak(let end), .eyes(let end), .stretch(_, let end):
            updateCountdown(end: end, now: .now)
        }
        if NotchOverlay.shared.item?.id != id { showOverlay() }
    }

    private func showOverlay() {
        let view = WellbeingOverlay(module: self).notchStyle()
        NotchOverlay.shared.present(id: id, size: CGSize(width: 400, height: 128), AnyView(view))
    }

    fileprivate func startBreak() {
        guard !isSuspended, reminder == .breakPrompt else { return }
        resetUsage()
        breakSnoozedUntil = nil
        setReminder(.takingBreak(Date().addingTimeInterval(300)))
    }

    fileprivate func endBreak(snooze: Bool = false) {
        breakActive = 0
        breakSnoozedUntil = snooze ? snoozeDate : nil
        setReminder(nil)
    }

    fileprivate func startEyeRest() {
        guard !isSuspended, reminder == .eyePrompt else { return }
        eyeSnoozedUntil = nil
        setReminder(.eyes(Date().addingTimeInterval(20)))
    }

    fileprivate func endEyeRest(snooze: Bool) {
        eyeActive = 0
        eyeSnoozedUntil = snooze ? snoozeDate : nil
        setReminder(nil)
    }

    private var snoozeDate: Date { Date().addingTimeInterval(Double(snoozeMinutes) * 60) }

    fileprivate func dismissBedtime(snooze: Bool) {
        guard case .bedtime(let bedtime) = reminder else { return }
        if !snooze { bedtimeResolvedDay = dayKey(for: bedtime) }
        bedtimeSnoozedUntil = snooze ? snoozeDate.timeIntervalSince1970 : 0
        setReminder(nil)
    }

    fileprivate var canStartStretch: Bool {
        running && !isSuspended && breathStart == nil &&
            (reminder == .breakPrompt || (reminder == nil && NotchOverlay.shared.item == nil))
    }

    fileprivate func startStretch() {
        guard canStartStretch else { return }
        resetUsage()
        breakSnoozedUntil = nil
        setReminder(.stretch(0, Date().addingTimeInterval(20)))
    }

    fileprivate func cancelStretch() {
        guard case .stretch = reminder else { return }
        setReminder(nil)
    }

    private func completeBreak(at date: Date) {
        let key = dayKey(for: date)
        let count = days[key]?.breaks ?? 0
        days[key, default: WellbeingDay()].breaks = max(0, min(count, Int.max - 1) + 1)
        progress = days[currentDay] ?? WellbeingDay()
        saveProgress()
        setReminder(nil)
    }

    fileprivate func target(for goal: WellbeingGoal) -> Int {
        switch goal {
        case .breaks: min(20, max(1, breakGoal))
        case .water: min(20, max(1, waterGoal))
        case .mindful: min(60, max(1, mindfulGoal))
        }
    }

    fileprivate var recentDays: [(date: Date, totals: WellbeingDay)] {
        let calendar = Calendar.autoupdatingCurrent
        let today = calendar.startOfDay(for: .now)
        return (-6...0).compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: offset, to: today) else { return nil }
            return (date, days[dayKey(for: date)] ?? WellbeingDay())
        }
    }

    fileprivate func streak(for goal: WellbeingGoal) -> Int {
        let calendar = Calendar.autoupdatingCurrent
        let today = calendar.startOfDay(for: .now)
        let target = target(for: goal)
        var date = today
        var count = 0
        while true {
            if let totals = days[dayKey(for: date)], goal.value(in: totals) >= target {
                count += 1
            } else if date != today {
                break
            }
            guard let previous = calendar.date(byAdding: .day, value: -1, to: date) else { break }
            date = previous
        }
        return count
    }

    func notchView() -> AnyView { AnyView(WellbeingPane(module: self).notchStyle()) }
    func widgetView() -> AnyView? { AnyView(WellbeingWidget(module: self).notchStyle()) }
    func settingsView() -> AnyView? { AnyView(WellbeingSettings(module: self)) }
}

private struct WellbeingOverlay: View {
    @ObservedObject var module: WellbeingModule

    var body: some View {
        VStack(spacing: 8) {
            switch module.reminder {
            case .breakPrompt:
                Label("Time for a break", systemImage: "figure.walk").font(.headline)
                Text("Step away and move around for a few minutes.").foregroundStyle(Theme.secondary)
                HStack {
                    Button("Start 5-min break") { module.startBreak() }.buttonStyle(.borderedProminent)
                    Button("Stretch") { module.startStretch() }
                    Button("Skip") { module.endBreak() }
                    Button(snoozeTitle) { module.endBreak(snooze: true) }
                }
            case .takingBreak:
                Label("Break in progress", systemImage: "figure.walk").font(.headline)
                Text(String(format: "%d:%02d", module.remaining / 60, module.remaining % 60))
                    .font(.system(size: 24, weight: .semibold)).monospacedDigit()
                Button("End break early") { module.endBreak() }
            case .eyePrompt:
                Label("Time to rest your eyes", systemImage: "eye").font(.headline)
                Text("Focus on something 20 feet away for 20 seconds.").foregroundStyle(Theme.secondary)
                HStack {
                    Button("Start eye rest") { module.startEyeRest() }.buttonStyle(.borderedProminent)
                    Button("Skip") { module.endEyeRest(snooze: false) }
                    Button(snoozeTitle) { module.endEyeRest(snooze: true) }
                }
            case .eyes:
                Label("Look 20 feet away", systemImage: "eye").font(.headline)
                Text("\(module.remaining) seconds").font(.system(size: 19, weight: .semibold)).monospacedDigit()
                Button("End eye rest") { module.endEyeRest(snooze: false) }
            case .stretch(let step, _):
                let stretch = WellbeingStretch.sequence[step]
                Label(stretch.title, systemImage: "figure.flexibility").font(.headline)
                Text(stretch.instruction).foregroundStyle(Theme.secondary)
                Text("Step \(step + 1) of \(WellbeingStretch.sequence.count) · \(module.remaining)s")
                    .monospacedDigit()
                Button("End stretch") { module.cancelStretch() }
            case .bedtime:
                Label("Time to wind down", systemImage: "moon.stars").font(.headline)
                Text("Wrap up what you’re doing and step away from the screen.").foregroundStyle(Theme.secondary)
                HStack {
                    Button("Dismiss for tonight") { module.dismissBedtime(snooze: false) }.buttonStyle(.borderedProminent)
                    Button(snoozeTitle) { module.dismissBedtime(snooze: true) }
                }
            case nil:
                EmptyView()
            }
        }
        .font(.system(size: 11))
        .controlSize(.small)
        .tint(Theme.accent)
        .multilineTextAlignment(.center)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var snoozeTitle: String { "Snooze \(module.snoozeMinutes) min" }
}

private struct WellbeingRing: View {
    var progress: Double
    var color: Color
    var size: CGFloat
    var thickness: CGFloat = 5

    var body: some View {
        ZStack {
            Circle().strokeBorder(color.opacity(0.2), lineWidth: thickness)
            Circle().inset(by: thickness / 2)
                .trim(from: 0, to: min(max(progress, 0), 1))
                .stroke(color, style: StrokeStyle(lineWidth: thickness, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

private struct WellbeingPane: View {
    @ObservedObject var module: WellbeingModule
    @ObservedObject private var overlay = NotchOverlay.shared

    private var goalsMet: Int {
        WellbeingGoal.allCases.filter { Int($0.progress(in: module.progress)) >= module.target(for: $0) }.count
    }

    var body: some View {
        VStack(spacing: 6) {
            NotchHeader("Health", subtitle: "\(goalsMet) of \(WellbeingGoal.allCases.count) goals") {
                NotchChip("Today", symbol: "heart.fill", tint: Theme.green)
            } trailing: {
                NotchPillButton(title: "Stretch", symbol: "figure.flexibility", prominent: false) { module.startStretch() }
                    .disabled(!module.canStartStretch || overlay.item != nil)
                    .notchHelp("Four 20-second stretches")
            }
            HStack(spacing: 0) {
                VStack(spacing: 8) {
                    HStack { NotchLabel(text: "Daily goals"); Spacer() }
                    HStack(spacing: 4) {
                        ForEach(WellbeingGoal.allCases, id: \.self) { goal($0) }
                    }
                    Spacer(minLength: 0)
                    HStack(spacing: 5) {
                        Label("Water", systemImage: "drop.fill")
                            .foregroundStyle(Theme.blue).lineLimit(1).notchHelp("Glasses of water")
                        Spacer(minLength: 0)
                        NotchIconButton(symbol: "minus", size: 22, help: "Remove a glass") { module.addWater(-1) }
                            .accessibilityLabel("Remove a glass of water")
                            .disabled(module.progress.water == 0)
                        NotchIconButton(symbol: "plus", size: 22, help: "Add a glass") { module.addWater(1) }
                            .accessibilityLabel("Add a glass of water")
                    }
                }
                .padding(.trailing, 12)
                NotchVDivider()
                WellbeingHistory(module: module)
                    .frame(minWidth: 190)
                    .padding(.horizontal, 12)
                NotchVDivider()
                VStack(spacing: 6) {
                    HStack { NotchLabel(text: "Box breathing"); Spacer() }
                    WellbeingBreathing(start: module.breathStart)
                        .frame(maxHeight: .infinity)
                    NotchPillButton(title: module.breathStart == nil ? "Start breathing" : "Finish",
                                    symbol: module.breathStart == nil ? "wind" : "stop.fill") { module.toggleBreathing() }
                        .disabled(module.breathStart == nil && module.reminder != nil)
                }
                .frame(minWidth: 130)
                .padding(.leading, 12)
            }
        }
        .font(.system(size: 11))
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .onDisappear { module.stopBreathing() }
    }

    private func goal(_ goal: WellbeingGoal) -> some View {
        let value = goal.progress(in: module.progress)
        let target = module.target(for: goal)
        let streak = module.streak(for: goal)
        return VStack(spacing: 5) {
            ZStack {
                WellbeingRing(progress: value / Double(target), color: goal.color, size: 35, thickness: 3)
                Text("\(Int(value))/\(target)").font(.system(size: 10, weight: .semibold))
                    .monospacedDigit().lineLimit(1).minimumScaleFactor(0.65)
                    .frame(width: 31)
            }
            Text(goal.rawValue).foregroundStyle(Theme.secondary).lineLimit(1)
            Label("\(streak)d", systemImage: "flame").lineLimit(1).minimumScaleFactor(0.75)
                .foregroundStyle(streak > 0 ? goal.color : Theme.secondary)
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(goal.rawValue)
        .accessibilityValue("\(Int(value)) of \(target), streak: \(streak) days")
        .notchHelp("\(goal.rawValue) streak: \(streak) days")
    }
}

private struct WellbeingHistory: View {
    @ObservedObject var module: WellbeingModule

    var body: some View {
        let days = module.recentDays
        Group {
            VStack(alignment: .leading, spacing: 10) {
                NotchLabel(text: "Last 7 days")
                Grid(alignment: .center, horizontalSpacing: 4, verticalSpacing: 6) {
                    GridRow {
                        Color.clear.frame(width: 16, height: 1)
                        ForEach(days, id: \.date) { day in
                            let isToday = Calendar.current.isDateInToday(day.date)
                            Text(day.date.bnFormatted(.dateTime.weekday(.narrow)))
                                .fontWeight(isToday ? .bold : .regular)
                                .foregroundStyle(isToday ? .white : Theme.secondary)
                                .lineLimit(1)
                                .frame(maxWidth: .infinity)
                                .notchHelp(day.date.bnFormatted(date: .complete, time: .omitted))
                        }
                    }
                    ForEach(WellbeingGoal.allCases, id: \.self) { goal in
                        GridRow {
                            Image(systemName: goal.historySymbol)
                                .foregroundStyle(goal.color)
                                .frame(width: 16)
                                .notchHelp(goal.historyLabel)
                            ForEach(days, id: \.date) { day in
                                let value = goal.value(in: day.totals)
                                Text(value, format: .number)
                                    .fontWeight(value >= module.target(for: goal) ? .bold : .regular)
                                    .foregroundStyle(value > 0 ? goal.color : Theme.secondary)
                                    .lineLimit(1).fixedSize()
                                    .frame(maxWidth: .infinity)
                                    .notchHelp("\(day.date.bnFormatted(date: .abbreviated, time: .omitted)): \(value) \(goal.historyLabel.lowercased())")
                            }
                        }
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Last 7 days")
                .accessibilityValue(days.map { "\($0.date.bnFormatted(date: .abbreviated, time: .omitted)): \(daySummary($0.totals))" }.joined(separator: "; "))
                .font(.system(size: 10))
            }
            .monospacedDigit()
        }
    }

    private func daySummary(_ totals: WellbeingDay) -> String {
        "\(totals.breaks) breaks, \(totals.water) glasses of water, \(WellbeingGoal.mindful.value(in: totals)) mindful minutes"
    }
}

private struct WellbeingBreathing: View {
    let start: TimeInterval?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: start == nil || reduceMotion)) { _ in
            if reduceMotion, start != nil {
                TimelineView(.periodic(from: .now, by: 0.25)) { _ in guidance }
            } else {
                guidance
            }
        }
    }

    private var guidance: some View {
        let elapsed = start.map { max(0, ProcessInfo.processInfo.systemUptime - $0) } ?? 0
        let cycle = elapsed.truncatingRemainder(dividingBy: 16)
        let phase = Int(cycle / 4)
        let fraction = cycle.truncatingRemainder(dividingBy: 4) / 4
        let scale = [fraction, 1, 1 - fraction, 0][phase]
        let labels = ["Breathe in", "Hold gently", "Breathe out", "Hold gently"]
        return VStack(spacing: 4) {
            ZStack {
                Circle().strokeBorder(Theme.accent.opacity(0.2), lineWidth: 1).frame(width: 61, height: 61)
                Circle().fill(Theme.accent.opacity(0.28))
                    .frame(width: 58, height: 58)
                    .scaleEffect(reduceMotion ? 0.75 : 0.48 + 0.52 * scale)
            }
            .accessibilityHidden(true)
            Text(start == nil ? "4-4-4-4 seconds" : "\(labels[phase]) · \(4 - Int(fraction * 4))s")
                .foregroundStyle(Theme.secondary).monospacedDigit()
                .multilineTextAlignment(.center)
        }
    }
}

private struct WellbeingWidget: View {
    @ObservedObject var module: WellbeingModule
    @Environment(\.dashboardTitlesWidget) private var titled

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if !titled {
                HStack(spacing: 4) {
                    Image(systemName: "heart.fill").font(.system(size: 9)).foregroundStyle(Theme.green)
                    Text("Health").font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.secondary)
                    Spacer(minLength: 0)
                }
            }
            ZStack {
                WellbeingRing(progress: Double(module.progress.breaks) / Double(max(1, module.breakGoal)), color: Theme.green, size: 56)
                WellbeingRing(progress: Double(module.progress.water) / Double(max(1, module.waterGoal)), color: Theme.blue, size: 42)
                WellbeingRing(progress: module.progress.mindfulSeconds / (60 * Double(max(1, module.mindfulGoal))), color: Theme.purple, size: 28)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Wellbeing")
        .accessibilityValue("\(module.progress.breaks) of \(module.target(for: .breaks)) breaks, \(module.progress.water) of \(module.target(for: .water)) glasses, \(WellbeingGoal.mindful.value(in: module.progress)) of \(module.target(for: .mindful)) mindful minutes")
    }
}

private struct WellbeingSettings: View {
    @ObservedObject var module: WellbeingModule

    var body: some View {
        Form {
            Section("Reminders") {
                Toggle("Break reminders", isOn: $module.breakReminders)
                if module.breakReminders {
                    Stepper("Break every \(module.interval) active minutes", value: $module.interval, in: 10...180, step: 5)
                }
                Toggle("Eye-rest reminders", isOn: $module.eyeRest)
                if module.eyeRest {
                    Stepper("Eye rest every \(module.eyeInterval) active minutes", value: $module.eyeInterval, in: 5...60, step: 5)
                }
                Toggle("Bedtime reminder", isOn: $module.bedtimeEnabled)
                if module.bedtimeEnabled {
                    DatePicker("Bedtime (local time)", selection: bedtime, displayedComponents: .hourAndMinute)
                }
                Stepper("Snooze for \(module.snoozeMinutes) minutes", value: $module.snoozeMinutes, in: 5...30, step: 5)
                Text("Reminders pause while locked. Two minutes without input resets the break and eye-rest timers.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Daily goals") {
                Stepper("Breaks: \(module.breakGoal)", value: $module.breakGoal, in: 1...20)
                Stepper("Water glasses: \(module.waterGoal)", value: $module.waterGoal, in: 1...20)
                Stepper("Mindful minutes: \(module.mindfulGoal)", value: $module.mindfulGoal, in: 1...60)
                Text("Streaks use your current goals. Up to 366 recorded days are kept on this Mac.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var bedtime: Binding<Date> {
        let calendar = Calendar.autoupdatingCurrent
        return Binding {
            calendar.date(from: DateComponents(year: 2001, month: 1, day: 15,
                                               hour: module.bedtimeMinute / 60,
                                               minute: module.bedtimeMinute % 60)) ?? .now
        } set: { date in
            let parts = calendar.dateComponents([.hour, .minute], from: date)
            module.bedtimeMinute = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        }
    }
}
