import SwiftUI
import AppKit

enum TimerMode: String {
    case pomodoro, countdown
}

enum TimerPhase: String {
    case focus, shortBreak, longBreak, countdown

    var label: String {
        switch self {
        case .focus: "Focus"
        case .shortBreak: "Short break"
        case .longBreak: "Long break"
        case .countdown: "Countdown"
        }
    }

    var isBreak: Bool { self == .shortBreak || self == .longBreak }
}

enum TimerPreset: CaseIterable {
    case work, shortBreak, longBreak, quick, custom

    var title: String {
        switch self {
        case .work: "Work"
        case .shortBreak: "Short Break"
        case .longBreak: "Long Break"
        case .quick: "Quick Timer"
        case .custom: "Custom"
        }
    }
    var symbol: String {
        switch self {
        case .work: "briefcase.fill"
        case .shortBreak: "cup.and.saucer.fill"
        case .longBreak: "figure.walk"
        case .quick: "timer"
        case .custom: "slider.horizontal.3"
        }
    }
    var isBreak: Bool { self == .shortBreak || self == .longBreak }
    var maxMinutes: Int {
        switch self {
        case .work: 120
        case .shortBreak: 30
        case .longBreak: 60
        case .quick, .custom: 240
        }
    }
}

/// Something the timer is attached to (a calendar event or a task), stored locally.
struct TimerFocusTarget: Codable, Equatable, Identifiable {
    let id: String
    let title: String
    let detail: String
    let kind: String
}

/// Pomodoro (focus / short break / long break cycles) and plain countdowns.
/// Uses an end date, so the remaining time stays right across sleep.
@MainActor
final class TimerModule: NotchModule, ObservableObject {
    let id = "timer"
    let title = "Focus Timer"
    let symbol = "timer"
    let category = ModuleCategory.productivity
    let summary = "Pomodoro and countdown timers with a live activity and a done overlay."
    let hasNotchTab = true
    let preferredHeight: CGFloat = 200

    @Published private(set) var mode: TimerMode = .pomodoro
    @Published private(set) var phase: TimerPhase = .focus
    @Published private(set) var remaining: TimeInterval
    @Published private(set) var total: TimeInterval
    @Published private(set) var isRunning = false
    /// A session exists (running or paused). False = idle, showing the phase that is queued next.
    @Published private(set) var isActive = false
    /// Focus sessions finished since the last reset. Drives the cycle dots and the long break.
    @Published private(set) var completedFocus = 0

    @Published private(set) var countdownKind = TimerPreset.quick
    @Published private(set) var sessionsToday = 0
    @Published private(set) var focusTarget: TimerFocusTarget?
    /// Task target of the focus session that just finished, offered for "Mark done".
    @Published private(set) var finishedTask: TimerFocusTarget?

    private var countdownTotal: TimeInterval = 300
    private var endDate: Date?
    private var ticker: Timer?
    private var doneTask: Task<Void, Never>?
    private var wakeObserver: NSObjectProtocol?
    private var clockObserver: NSObjectProtocol?
    private var enabled = false

    private static let liveID = "timer"
    private static let overlayID = "timer.done"

    init() {
        remaining = TimerPrefs.focusSeconds
        total = TimerPrefs.focusSeconds
        if let data = UserDefaults.standard.data(forKey: prefKey("timer", "focusTarget")) {
            focusTarget = try? JSONDecoder().decode(TimerFocusTarget.self, from: data)
        }
        sessionsToday = Self.storedSessions()
    }

    var selectedPreset: TimerPreset {
        if mode == .countdown { return countdownKind }
        switch phase {
        case .focus, .countdown: return .work
        case .shortBreak: return .shortBreak
        case .longBreak: return .longBreak
        }
    }

    func selectPreset(_ preset: TimerPreset) {
        guard enabled else { return }
        let keep = completedFocus
        switch preset {
        case .work, .shortBreak, .longBreak:
            mode = .pomodoro
            reset()
            completedFocus = keep
            phase = preset == .work ? .focus : (preset == .shortBreak ? .shortBreak : .longBreak)
        case .quick, .custom:
            mode = .countdown
            countdownKind = preset
            countdownTotal = TimeInterval((preset == .quick ? TimerPrefs.quickMinutes : TimerPrefs.customMinutes) * 60)
            reset()
        }
        total = duration(phase)
        remaining = total
    }

    func setFocusTarget(_ target: TimerFocusTarget?) {
        focusTarget = target
        if isRunning { refreshLive() }
        let key = prefKey("timer", "focusTarget")
        if let target, let data = try? JSONEncoder().encode(target) {
            UserDefaults.standard.set(data, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    func markTargetDone() {
        guard let target = finishedTask, target.id.hasPrefix("task:"),
              let tasks = ModuleRegistry.shared.module("tasks") as? TasksModule else { return }
        tasks.markDone(taskID: String(target.id.dropFirst(5)))
        finishedTask = nil
        if focusTarget == target { setFocusTarget(nil) }
    }

    func dismissFinishedTask() { finishedTask = nil }

    private static func dayKey() -> String { Date().formatted(.iso8601.year().month().day()) }

    private static func storedSessions() -> Int {
        let d = UserDefaults.standard
        return d.string(forKey: prefKey("timer", "sessionsDay")) == dayKey() ? d.integer(forKey: prefKey("timer", "sessionsCount")) : 0
    }

    private func recordSession() {
        let count = Self.storedSessions() + 1
        UserDefaults.standard.set(Self.dayKey(), forKey: prefKey("timer", "sessionsDay"))
        UserDefaults.standard.set(count, forKey: prefKey("timer", "sessionsCount"))
        sessionsToday = count
    }

    var progress: Double {
        guard total > 0 else { return 0 }
        return min(1, max(0, 1 - secondsLeft / total))
    }

    var secondsLeft: TimeInterval { endDate.map { max(0, $0.timeIntervalSinceNow) } ?? remaining }
    var controlTitle: String { isRunning ? "Pause" : isActive ? "Resume" : "Start" }

    // MARK: Controls

    func setMode(_ newMode: TimerMode) {
        guard newMode != mode else { return }
        mode = newMode
        reset()
    }

    /// Starts or resumes the current phase.
    func startSession() {
        guard enabled, !isRunning else { return }
        dismissAlert()
        finishedTask = nil
        if !isActive {
            total = duration(phase)
            remaining = total
            isActive = true
        }
        guard remaining > 0 else { return }
        endDate = Date().addingTimeInterval(remaining)
        isRunning = true
        checkDeadline()
        refreshLive()
    }

    func pause() {
        guard isRunning else { return }
        let left = secondsLeft
        guard left > 0 else {
            complete(notify: true)
            return
        }
        remaining = left
        endDate = nil
        isRunning = false
        ticker?.invalidate()
        ticker = nil
        refreshLive()
    }

    func toggle() {
        isRunning ? pause() : startSession()
    }

    func startPomodoro() {
        setMode(.pomodoro)
        startSession()
    }

    func startCountdown(minutes: Int) {
        guard enabled else { return }
        let m = min(max(minutes, 1), 240)
        mode = .countdown
        countdownTotal = TimeInterval(m * 60)
        reset()
        startSession()
    }

    /// Ends the current pomodoro phase early. Counts as done, no alert.
    func skip() {
        guard mode == .pomodoro, isActive else { return }
        complete(notify: isRunning && secondsLeft <= 0)
    }

    /// Stops everything and goes back to the first phase.
    func reset() {
        ticker?.invalidate()
        ticker = nil
        endDate = nil
        isRunning = false
        isActive = false
        completedFocus = 0
        phase = mode == .pomodoro ? .focus : .countdown
        total = duration(phase)
        remaining = total
        removeLive()
        dismissAlert()
    }

    /// Called from settings. Idle phases pick up new lengths right away, running ones keep theirs.
    func settingsChanged() {
        guard !isActive else { return }
        sessionsToday = Self.storedSessions()
        if mode == .countdown {
            countdownTotal = TimeInterval((countdownKind == .quick ? TimerPrefs.quickMinutes : TimerPrefs.customMinutes) * 60)
        }
        total = duration(phase)
        remaining = total
    }

    // MARK: Internals

    private func duration(_ p: TimerPhase) -> TimeInterval {
        switch p {
        case .focus: TimerPrefs.focusSeconds
        case .shortBreak: TimerPrefs.shortSeconds
        case .longBreak: TimerPrefs.longSeconds
        case .countdown: countdownTotal
        }
    }

    private func checkDeadline() {
        guard isRunning, let endDate else { return }
        ticker?.invalidate()
        if endDate <= .now {
            complete(notify: true)
        } else {
            let timer = Timer(fire: endDate, interval: 0, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.checkDeadline() }
            }
            RunLoop.main.add(timer, forMode: .common)
            ticker = timer
        }
    }

    /// Finishes the current phase and queues the next one. Does not auto-start it.
    private func complete(notify: Bool) {
        ticker?.invalidate()
        ticker = nil
        endDate = nil
        isRunning = false
        isActive = false

        let finished = phase
        if mode == .pomodoro {
            if finished == .focus {
                completedFocus += 1
                recordSession()
                if let target = focusTarget, target.kind == "task" { finishedTask = target }
            }
            if finished == .focus {
                phase = completedFocus % TimerPrefs.cycles == 0 ? .longBreak : .shortBreak
            } else {
                phase = .focus
            }
            total = duration(phase)
        }
        remaining = total
        removeLive()

        if notify { alertDone(finished: finished) }
    }

    private func alertDone(finished: TimerPhase) {
        NSSound(named: "Glass")?.play()

        let subtitle: String
        let primary: String?
        if mode == .pomodoro && finished == .focus {
            subtitle = phase == .longBreak ? "Focus done. Time for a long break." : "Focus done. Time for a short break."
            primary = "Start break"
        } else if mode == .pomodoro {
            subtitle = "Break over. Ready for the next focus?"
            primary = "Start focus"
        } else {
            subtitle = "Countdown finished."
            primary = nil
        }

        let card = TimerDoneView(
            title: "Time's up",
            subtitle: subtitle,
            primary: primary,
            onPrimary: { [weak self] in
                self?.dismissAlert()
                self?.startSession()
            },
            onDismiss: { [weak self] in self?.dismissAlert() }
        )
        NotchOverlay.shared.present(id: Self.overlayID, size: CGSize(width: 380, height: 60), AnyView(card))

        doneTask?.cancel()
        doneTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            NotchOverlay.shared.dismiss(id: Self.overlayID)
            self.doneTask = nil
        }
    }

    private func dismissAlert() {
        doneTask?.cancel()
        doneTask = nil
        NotchOverlay.shared.dismiss(id: Self.overlayID)
    }

    private func refreshLive() {
        guard isRunning else {
            removeLive()
            return
        }
        LiveActivityCenter.shared.set(LiveActivity(
            id: Self.liveID,
            priority: 10,
            leading: AnyView(TimerLiveRing(module: self)),
            trailing: AnyView(TimerLiveClock(module: self)),
            below: focusTarget.map { target in
                AnyView(Text(target.title).font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.secondary)
                    .lineLimit(1).padding(.horizontal, 10))
            }
        ))
    }

    private func removeLive() {
        LiveActivityCenter.shared.remove(Self.liveID)
    }

    // MARK: NotchModule

    func start() {
        guard !enabled else { return }
        enabled = true
        settingsChanged()
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.checkDeadline() } }
        clockObserver = NotificationCenter.default.addObserver(
            forName: .NSSystemClockDidChange, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.checkDeadline() } }
    }

    func stop() {
        enabled = false
        reset()
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        if let clockObserver { NotificationCenter.default.removeObserver(clockObserver) }
        wakeObserver = nil
        clockObserver = nil
    }

    func notchView() -> AnyView { AnyView(TimerTabView(module: self)) }

    func widgetView() -> AnyView? { AnyView(TimerWidgetView(module: self)) }

    func settingsView() -> AnyView? { AnyView(TimerSettingsView(module: self)) }

    func quickActions() -> [QuickAction] {
        let pause = isRunning
        let primary = QuickAction(id: "timer.toggle",
                                  title: isActive ? "\(controlTitle) timer" : "Start \(phase.label.lowercased()) timer",
                                  symbol: isRunning ? "pause.fill" : "play.fill",
                                  keywords: ["timer", "pause", "resume", "pomodoro"]) { [weak self] in
            if pause { self?.pause() } else { self?.startSession() }
        }
        let pomodoro = QuickAction(id: "timer.pomodoro", title: "Start Pomodoro", symbol: "timer",
                                   keywords: ["focus", "pomodoro", "work", "timer"]) { [weak self] in self?.startPomodoro() }
        let stop = QuickAction(id: "timer.stop", title: "Stop timer", symbol: "stop.fill",
                               keywords: ["timer", "stop", "cancel", "reset"]) { [weak self] in self?.reset() }
        var actions = [primary]
        if mode == .countdown { actions.append(pomodoro) }
        if isActive { actions.append(stop) }
        return actions
    }
}

/// Timer lengths from defaults, clamped to sane ranges.
enum TimerPrefs {
    private static func key(_ k: String) -> String { prefKey("timer", k) }

    private static func int(_ k: String, _ def: Int, _ range: ClosedRange<Int>) -> Int {
        let v = UserDefaults.standard.object(forKey: key(k)) as? Int ?? def
        return min(max(v, range.lowerBound), range.upperBound)
    }

    static var focusMinutes: Int { int("focusMinutes", 25, 1...120) }
    static var shortMinutes: Int { int("shortMinutes", 5, 1...30) }
    static var longMinutes: Int { int("longMinutes", 15, 1...60) }
    static var quickMinutes: Int { int("quickMinutes", 5, 1...240) }
    static var customMinutes: Int { int("customMinutes", 5, 1...240) }
    static var cycles: Int { int("cycles", 4, 2...8) }

    static var focusSeconds: TimeInterval { TimeInterval(focusMinutes * 60) }
    static var shortSeconds: TimeInterval { TimeInterval(shortMinutes * 60) }
    static var longSeconds: TimeInterval { TimeInterval(longMinutes * 60) }
}
