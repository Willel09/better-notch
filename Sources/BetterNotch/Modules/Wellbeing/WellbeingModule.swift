import AppKit
import CoreGraphics
import SwiftUI

private struct WellbeingDay: Codable {
    var breaks = 0
    var water = 0
    var mindfulSeconds = 0.0
}

private enum WellbeingReminder: Equatable {
    case breakPrompt, takingBreak(Date), eyes(Date)
}

@MainActor
final class WellbeingModule: NotchModule, ObservableObject {
    let id = "wellbeing", title = "Wellbeing", symbol = "heart.fill", category = ModuleCategory.productivity
    let summary = "Take breaks, rest your eyes and track water and mindful minutes."
    let hasNotchTab = true
    let preferredHeight: CGFloat = 194

    @AppStorage(prefKey("wellbeing", "breakGoal")) fileprivate var breakGoal = 8 { didSet { objectWillChange.send() } }
    @AppStorage(prefKey("wellbeing", "waterGoal")) fileprivate var waterGoal = 8 { didSet { objectWillChange.send() } }
    @AppStorage(prefKey("wellbeing", "mindfulGoal")) fileprivate var mindfulGoal = 10 { didSet { objectWillChange.send() } }
    @AppStorage(prefKey("wellbeing", "interval")) fileprivate var interval = 50 { didSet { objectWillChange.send() } }
    @AppStorage(prefKey("wellbeing", "eyeRest")) fileprivate var eyeRest = false {
        didSet {
            eyeActive = 0
            if !eyeRest, case .eyes = reminder { setReminder(nil) }
            objectWillChange.send()
        }
    }
    @AppStorage(prefKey("wellbeing", "dailyProgress")) private var dailyProgress = Data()
    @Published fileprivate private(set) var progress = WellbeingDay()
    @Published fileprivate private(set) var breathStart: TimeInterval?
    @Published fileprivate private(set) var reminder: WellbeingReminder?
    @Published fileprivate private(set) var remaining = 0

    private var days: [String: WellbeingDay] = [:]
    private var currentDay = ""
    private var timer: Timer?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var locked = false
    private var asleep = false
    private var lastTick = 0.0
    private var lastBreathCredit = 0.0
    private var unsavedBreath = 0.0
    private var breakActive = 0.0
    private var eyeActive = 0.0
    private var snoozedUntil: Date?

    func start() {
        guard timer == nil else { return }
        days = (try? JSONDecoder().decode([String: WellbeingDay].self, from: dailyProgress)) ?? [:]
        importLegacyProgress()
        refreshDay()
        locked = (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
        let distributed = DistributedNotificationCenter.default()
        distributed.addObserver(self, selector: #selector(lock), name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        distributed.addObserver(self, selector: #selector(unlock), name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
        let workspace = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.asleep = true
                self?.pause()
            }
        })
        workspaceObservers.append(workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.asleep = false
                self?.lastTick = ProcessInfo.processInfo.systemUptime
            }
        })
        lastTick = ProcessInfo.processInfo.systemUptime
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    func stop() {
        stopBreathing()
        timer?.invalidate()
        timer = nil
        DistributedNotificationCenter.default().removeObserver(self)
        workspaceObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        workspaceObservers.removeAll()
        setReminder(nil)
        resetUsage()
        snoozedUntil = nil
        asleep = false
        locked = false
    }

    @objc private func lock() {
        locked = true
        pause()
    }

    @objc private func unlock() {
        locked = false
        lastTick = ProcessInfo.processInfo.systemUptime
    }

    private func pause() {
        stopBreathing()
        resetUsage()
        // A running break can finish while the user is away; prompts should not remain visible.
        if case .takingBreak = reminder {
            NotchOverlay.shared.dismiss(id: id)
        } else {
            setReminder(nil)
        }
    }

    private func dayKey(for date: Date) -> String {
        let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: date)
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

    private func refreshDay() {
        let today = dayKey(for: .now)
        guard today != currentDay else { return }
        currentDay = today
        progress = days[today] ?? WellbeingDay()
    }

    private func saveProgress() {
        if let data = try? JSONEncoder().encode(days) { dailyProgress = data }
        unsavedBreath = 0
    }

    fileprivate func addWater(_ change: Int) {
        refreshDay()
        progress.water = max(0, progress.water + change)
        days[currentDay] = progress
        saveProgress()
    }

    fileprivate func toggleBreathing() {
        if breathStart != nil {
            stopBreathing()
        } else {
            guard !locked, !asleep, reminder == nil else { return }
            let now = ProcessInfo.processInfo.systemUptime
            lastBreathCredit = now
            breathStart = now
        }
    }

    fileprivate func stopBreathing() {
        guard breathStart != nil else { return }
        creditBreathing(until: ProcessInfo.processInfo.systemUptime, date: .now)
        breathStart = nil
        if unsavedBreath > 0 { saveProgress() }
    }

    private func creditBreathing(until uptime: TimeInterval, date: Date) {
        guard breathStart != nil else { return }
        let elapsed = min(2, max(0, uptime - lastBreathCredit))
        lastBreathCredit = uptime
        refreshDay()
        let midnight = Calendar.current.startOfDay(for: date)
        let today = min(date.timeIntervalSince(midnight), elapsed)
        if today < elapsed {
            let yesterday = dayKey(for: midnight.addingTimeInterval(-1))
            days[yesterday, default: WellbeingDay()].mindfulSeconds += elapsed - today
        }
        progress.mindfulSeconds += today
        days[currentDay] = progress
        unsavedBreath += elapsed
        if unsavedBreath >= 10 { saveProgress() }
    }

    private func resetUsage() {
        breakActive = 0
        eyeActive = 0
    }

    private func tick() {
        let date = Date()
        let uptime = ProcessInfo.processInfo.systemUptime
        let elapsed = min(2, max(0, uptime - lastTick))
        lastTick = uptime
        refreshDay()
        guard !locked, !asleep else { return }
        creditBreathing(until: uptime, date: date)
        if let reminder {
            switch reminder {
            case .breakPrompt:
                // Other modules can replace the overlay. Make the reminder eligible again.
                if NotchOverlay.shared.item?.id != id {
                    setReminder(nil)
                }
            case .takingBreak(let end):
                updateCountdown(end: end, now: date)
                if remaining == 0 {
                    let completionDay = dayKey(for: end)
                    days[completionDay, default: WellbeingDay()].breaks += 1
                    progress = days[currentDay] ?? WellbeingDay()
                    saveProgress()
                    setReminder(nil)
                } else if NotchOverlay.shared.item == nil {
                    showOverlay()
                }
            case .eyes(let end):
                updateCountdown(end: end, now: date)
                if remaining == 0 || NotchOverlay.shared.item?.id != id { endEyeRest() }
            }
            return
        }
        guard breathStart == nil else { return }
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        guard idle <= 120 else {
            resetUsage()
            return
        }
        if snoozedUntil == nil { breakActive += elapsed }
        if eyeRest { eyeActive += elapsed }
        guard NotchOverlay.shared.item == nil else { return }
        if snoozedUntil.map({ date >= $0 }) ?? (breakActive >= Double(interval) * 60) {
            setReminder(.breakPrompt)
        } else if eyeRest, eyeActive >= 20 * 60 {
            setReminder(.eyes(date.addingTimeInterval(20)))
        }
    }

    private func updateCountdown(end: Date, now: Date) {
        let count = max(0, Int(ceil(end.timeIntervalSince(now))))
        if remaining != count { remaining = count }
    }

    private func setReminder(_ reminder: WellbeingReminder?) {
        self.reminder = reminder
        guard let reminder else {
            NotchOverlay.shared.dismiss(id: id)
            return
        }
        switch reminder {
        case .breakPrompt: remaining = 0
        case .takingBreak(let end), .eyes(let end): updateCountdown(end: end, now: .now)
        }
        showOverlay()
    }

    private func showOverlay() {
        let view = WellbeingOverlay(module: self).notchStyle()
        NotchOverlay.shared.present(id: id, size: CGSize(width: 350, height: 112), AnyView(view))
    }

    fileprivate func startBreak() {
        guard reminder == .breakPrompt else { return }
        resetUsage()
        snoozedUntil = nil
        setReminder(.takingBreak(Date().addingTimeInterval(300)))
    }

    fileprivate func endBreak(snooze: Bool = false) {
        breakActive = 0
        snoozedUntil = snooze ? Date().addingTimeInterval(600) : nil
        setReminder(nil)
    }

    fileprivate func endEyeRest() {
        eyeActive = 0
        setReminder(nil)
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
                    Button("Skip") { module.endBreak() }
                    Button("Snooze 10 min") { module.endBreak(snooze: true) }
                }
            case .takingBreak:
                Label("Break in progress", systemImage: "figure.walk").font(.headline)
                Text(String(format: "%d:%02d", module.remaining / 60, module.remaining % 60))
                    .font(.system(size: 24, weight: .semibold)).monospacedDigit()
                Button("End break early") { module.endBreak() }
            case .eyes:
                Label("Look 20 feet away", systemImage: "eye").font(.headline)
                Text("\(module.remaining) seconds").font(.system(size: 19, weight: .semibold)).monospacedDigit()
                Button("Skip") { module.endEyeRest() }
            case nil:
                EmptyView()
            }
        }
        .font(.system(size: 11))
        .controlSize(.small)
        .tint(Theme.accent)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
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

    var body: some View {
        HStack(spacing: 10) {
            NotchCard {
                VStack(spacing: 10) {
                    HStack { NotchLabel(text: "Daily goals"); Spacer() }
                    HStack(spacing: 9) {
                        goal("Breaks", value: Double(module.progress.breaks), target: module.breakGoal, color: .green)
                        goal("Water", value: Double(module.progress.water), target: module.waterGoal, color: .cyan)
                        goal("Mindful min", value: module.progress.mindfulSeconds / 60, target: module.mindfulGoal, color: .purple)
                    }
                    Spacer(minLength: 0)
                    HStack {
                        Label("Water glasses", systemImage: "drop.fill").foregroundStyle(.cyan)
                        Spacer()
                        NotchIconButton(symbol: "minus", size: 23, help: "Remove a glass") { module.addWater(-1) }
                            .accessibilityLabel("Remove a glass of water")
                            .disabled(module.progress.water == 0)
                        NotchIconButton(symbol: "plus", size: 23, help: "Add a glass") { module.addWater(1) }
                            .accessibilityLabel("Add a glass of water")
                    }
                }
            }
            NotchCard {
                VStack(spacing: 6) {
                    HStack { NotchLabel(text: "Box breathing"); Spacer() }
                    WellbeingBreathing(start: module.breathStart)
                        .frame(maxHeight: .infinity)
                    Button(module.breathStart == nil ? "Start breathing" : "Finish") { module.toggleBreathing() }
                        .controlSize(.small)
                }
            }
        }
        .font(.system(size: 11))
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .onDisappear { module.stopBreathing() }
    }

    private func goal(_ title: String, value: Double, target: Int, color: Color) -> some View {
        VStack(spacing: 5) {
            ZStack {
                WellbeingRing(progress: value / Double(max(1, target)), color: color, size: 52)
                Text("\(Int(value))/\(target)").monospacedDigit().fontWeight(.semibold)
            }
            Text(title).foregroundStyle(Theme.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue("\(Int(value)) of \(target)")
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
            Text(start == nil ? "In · hold · out · hold, 4 seconds each" : "\(labels[phase]) · \(4 - Int(fraction * 4))s")
                .foregroundStyle(Theme.secondary).monospacedDigit()
        }
    }
}

private struct WellbeingWidget: View {
    @ObservedObject var module: WellbeingModule

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            NotchLabel(text: "Wellbeing")
            ZStack {
                WellbeingRing(progress: Double(module.progress.breaks) / Double(max(1, module.breakGoal)), color: .green, size: 56)
                WellbeingRing(progress: Double(module.progress.water) / Double(max(1, module.waterGoal)), color: .cyan, size: 42)
                WellbeingRing(progress: module.progress.mindfulSeconds / (60 * Double(max(1, module.mindfulGoal))), color: .purple, size: 28)
                Image(systemName: "heart.fill").font(.system(size: 9)).foregroundStyle(Theme.secondary)
            }
            .frame(maxWidth: .infinity)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Wellbeing")
        .accessibilityValue("\(module.progress.breaks) of \(module.breakGoal) breaks, \(module.progress.water) of \(module.waterGoal) glasses, \(Int(module.progress.mindfulSeconds / 60)) of \(module.mindfulGoal) mindful minutes")
    }
}

private struct WellbeingSettings: View {
    @ObservedObject var module: WellbeingModule

    var body: some View {
        Form {
            Section("Reminders") {
                Stepper("Break every \(module.interval) active minutes", value: $module.interval, in: 10...180, step: 5)
                Toggle("20-20-20 eye-rest reminders", isOn: $module.eyeRest)
                Text("Reminders pause when the screen locks. Two minutes without input resets the active-use timers.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Daily goals") {
                Stepper("Breaks: \(module.breakGoal)", value: $module.breakGoal, in: 1...20)
                Stepper("Water glasses: \(module.waterGoal)", value: $module.waterGoal, in: 1...20)
                Stepper("Mindful minutes: \(module.mindfulGoal)", value: $module.mindfulGoal, in: 1...60)
            }
        }
        .formStyle(.grouped)
    }
}
