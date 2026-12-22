import SwiftUI

enum TimerFormat {
    /// m:ss (rounds up, so a fresh 1:00 reads 1:00, not 0:59).
    static func clock(_ seconds: TimeInterval) -> String {
        let s = Int(ceil(max(0, seconds)))
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    static func customMinutes(_ input: String) -> Int? {
        guard let value = Int(input.trimmingCharacters(in: .whitespacesAndNewlines)),
              (1...240).contains(value) else { return nil }
        return value
    }
}

// MARK: - Focus targets

/// Loads today's calendar events and open tasks so the timer can be linked to one of them.
@MainActor
final class TimerTargetLoader: ObservableObject {
    @Published private(set) var targets: [TimerFocusTarget] = []
    private var task: Task<Void, Never>?

    func load() {
        task?.cancel()
        let wantEvents = Permissions.isGranted(.calendars)
        var result: [TimerFocusTarget] = []
        if ModuleRegistry.shared.isEnabled("tasks"), let tasks = ModuleRegistry.shared.module("tasks") as? TasksModule {
            let cal = Calendar.autoupdatingCurrent
            let startOfToday = cal.startOfDay(for: Date())
            let open = tasks.publicTasks.filter { !$0.completed }
            let relevant = open.filter { task in
                guard let due = task.due else { return false }
                return due < startOfToday || cal.isDateInToday(due)
            } + open.filter { $0.due == nil }
            result += relevant.prefix(8).map { task in
                let detail = task.due.map { "Task · due \($0.bnFormatted(date: .abbreviated, time: .omitted))" } ?? "Task · no due date"
                return TimerFocusTarget(id: "task:\(task.id)", title: task.title, detail: detail, kind: "task")
            }
        }
        guard wantEvents else {
            targets = result
            return
        }
        let store = Permissions.eventStore
        task = Task { [weak self] in
            let events = await Task.detached(priority: .utility) { () -> [TimerFocusTarget] in
                let cal = Calendar.autoupdatingCurrent
                guard let day = cal.dateInterval(of: .day, for: Date()) else { return [] }
                let predicate = store.predicateForEvents(withStart: day.start, end: day.end, calendars: nil)
                return store.events(matching: predicate)
                    .filter { $0.status != .canceled && !$0.isAllDay }
                    .sorted { $0.startDate < $1.startDate }
                    .prefix(8)
                    .map { event in
                        let time = "\(event.startDate.bnFormatted(date: .omitted, time: .shortened)) – \(event.endDate.bnFormatted(date: .omitted, time: .shortened))"
                        return TimerFocusTarget(id: "event:\(event.eventIdentifier ?? event.calendarItemIdentifier):\(event.startDate.timeIntervalSinceReferenceDate)",
                                                title: event.title ?? "Untitled Event", detail: "Event · \(time)", kind: "event")
                    }
            }.value
            guard let self, !Task.isCancelled else { return }
            self.targets = events + result
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }
}

// MARK: - Notch tab

struct TimerTabView: View {
    @ObservedObject var module: TimerModule
    @StateObject private var loader = TimerTargetLoader()
    @State private var editing = false
    @AppStorage(prefKey("timer", "focusMinutes")) private var focusMinutes = 25
    @AppStorage(prefKey("timer", "shortMinutes")) private var shortMinutes = 5
    @AppStorage(prefKey("timer", "longMinutes")) private var longMinutes = 15
    @AppStorage(prefKey("timer", "quickMinutes")) private var quickMinutes = 5
    @AppStorage(prefKey("timer", "customMinutes")) private var customMinutes = 5

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            NotchHeader("Pomodoro", subtitle: "\(module.sessionsToday) session\(module.sessionsToday == 1 ? "" : "s") today") {
            } trailing: {
                NotchChip("Edit", symbol: "pencil", selected: editing) { editing.toggle() }
            }
            HStack(alignment: .top, spacing: 12) {
                timerPane.frame(width: 232)
                NotchVDivider()
                presetPane.frame(width: 150)
                NotchVDivider()
                targetPane
            }
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .font(.system(size: 11))
        .onAppear { loader.load() }
        .onDisappear { loader.cancel() }
        .onChange(of: [focusMinutes, shortMinutes, longMinutes, quickMinutes, customMinutes]) { module.settingsChanged() }
    }

    // MARK: Timer

    private var modeTitle: String {
        switch module.selectedPreset {
        case .work: "Work"
        case .shortBreak: "Short Break"
        case .longBreak: "Long Break"
        case .quick: "Quick Timer"
        case .custom: "Custom"
        }
    }

    private var status: String {
        module.isRunning ? "Running" : module.isActive ? "Paused" : (module.selectedPreset.isBreak ? "Ready to rest" : "Ready to focus")
    }

    private var timerPane: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Image(systemName: module.selectedPreset.symbol).font(.system(size: 13)).foregroundStyle(Theme.orange)
                VStack(alignment: .leading, spacing: 0) {
                    Text(modeTitle).font(.system(size: 12, weight: .bold))
                    Text(module.isRunning ? (module.focusTarget?.title ?? status) : status)
                        .font(.system(size: 9)).foregroundStyle(module.isRunning && module.focusTarget != nil ? Theme.orange : Theme.secondary)
                        .lineLimit(1)
                }
            }
            HStack(spacing: 10) {
                NotchIconButton(symbol: "arrow.counterclockwise", size: 28, help: "Reset") { module.reset() }
                TimerRing(module: module, size: 92)
                NotchIconButton(symbol: "forward.fill", size: 28, help: "Skip this phase") { module.skip() }
                    .disabled(module.mode != .pomodoro || !module.isActive)
            }
            .frame(maxWidth: .infinity)
            Spacer(minLength: 0)
            if let done = module.finishedTask {
                HStack(spacing: 6) {
                    Text("Session done").font(.system(size: 9)).foregroundStyle(Theme.secondary)
                    NotchPillButton(title: "Mark done", symbol: "checkmark") { module.markTargetDone() }
                        .notchHelp("Complete “\(done.title)”")
                    NotchIconButton(symbol: "xmark", size: 16, help: "Dismiss") { module.dismissFinishedTask() }
                }
            }
            HStack(spacing: 6) {
                Image(systemName: module.focusTarget == nil ? "scope" : "scope").font(.system(size: 11))
                    .foregroundStyle(module.focusTarget == nil ? Theme.tertiary : Theme.orange)
                VStack(alignment: .leading, spacing: 0) {
                    Text(module.focusTarget?.title ?? "No focus target").font(.system(size: 10, weight: .bold)).lineLimit(1)
                    Text(module.focusTarget?.detail ?? "Select an event or task")
                        .font(.system(size: 8)).foregroundStyle(Theme.secondary).lineLimit(1)
                }
                if module.focusTarget != nil {
                    Spacer(minLength: 0)
                    NotchIconButton(symbol: "xmark", size: 16, help: "Clear focus target") { module.setFocusTarget(nil) }
                }
            }
        }
    }

    // MARK: Presets

    private func minutes(_ preset: TimerPreset) -> Binding<Int> {
        switch preset {
        case .work: $focusMinutes
        case .shortBreak: $shortMinutes
        case .longBreak: $longMinutes
        case .quick: $quickMinutes
        case .custom: $customMinutes
        }
    }

    private var presetPane: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(TimerPreset.allCases, id: \.self) { preset in
                let selected = module.selectedPreset == preset
                let value = minutes(preset)
                HStack(spacing: 7) {
                    Image(systemName: preset.symbol).font(.system(size: 11)).frame(width: 15)
                        .foregroundStyle(selected ? Theme.orange : Theme.secondary)
                    Text(preset.title).font(.system(size: 11, weight: selected ? .bold : .medium)).lineLimit(1)
                    Spacer(minLength: 2)
                    if editing {
                        NotchIconButton(symbol: "minus", size: 16, help: "Shorter") { value.wrappedValue = max(1, value.wrappedValue - 1) }
                        Text("\(value.wrappedValue)m").font(.system(size: 10, weight: .semibold).monospacedDigit())
                            .frame(minWidth: 24)
                        NotchIconButton(symbol: "plus", size: 16, help: "Longer") { value.wrappedValue = min(preset.maxMinutes, value.wrappedValue + 1) }
                    } else {
                        Text("\(value.wrappedValue)m").font(.system(size: 10).monospacedDigit()).foregroundStyle(Theme.secondary)
                    }
                }
                .padding(.horizontal, 6).frame(height: 26)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(selected ? Theme.card : .clear))
                .contentShape(Rectangle())
                .onTapGesture { if !editing { module.selectPreset(preset) } }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(selected ? .isSelected : .isButton)
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: Focus target

    private var targetPane: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Focus Target").font(.system(size: 12, weight: .bold))
                    Text("Attach this timer to today’s schedule.").font(.system(size: 9)).foregroundStyle(Theme.secondary)
                }
                Spacer()
                NotchIconButton(symbol: "arrow.clockwise", size: 20, help: "Refresh targets") { loader.load() }
            }
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 2) {
                    if loader.targets.isEmpty {
                        Text("No events or tasks for today.").font(.system(size: 10)).foregroundStyle(Theme.secondary)
                            .padding(.top, 8)
                    }
                    ForEach(loader.targets) { target in
                        let selected = module.focusTarget?.id == target.id
                        HStack(spacing: 8) {
                            Image(systemName: target.kind == "event" ? "calendar" : "checklist").font(.system(size: 13))
                                .frame(width: 18).foregroundStyle(.white.opacity(0.85))
                            VStack(alignment: .leading, spacing: 0) {
                                Text(target.title).font(.system(size: 10, weight: .bold)).lineLimit(1).notchHelp(target.title)
                                Text(target.detail).font(.system(size: 8)).foregroundStyle(Theme.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            NotchPillButton(title: selected ? "Selected" : "Select", prominent: !selected) {
                                module.setFocusTarget(selected ? nil : target)
                            }
                        }
                        .padding(.vertical, 3)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}

private struct TimerRing: View {
    @ObservedObject var module: TimerModule
    let size: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.5, paused: !module.isRunning)) { _ in
            ring
        }
    }

    private var ring: some View {
        let progress = module.progress
        let radius = size / 2 - 5
        let angle = Angle.degrees(-90 + 360 * progress)
        return ZStack {
            Circle().stroke(Color.white.opacity(0.10), lineWidth: 5)
            Circle()
                .trim(from: 0, to: max(0.001, progress))
                .stroke(AngularGradient(colors: [Theme.orange.opacity(0.55), Color(red: 0.86, green: 0.72, blue: 0.52)],
                                        center: .center, startAngle: .degrees(0), endAngle: .degrees(360 * max(progress, 0.01))),
                        style: StrokeStyle(lineWidth: 5, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Circle().fill(.white).frame(width: 8, height: 8)
                .offset(x: radius * CGFloat(cos(angle.radians)), y: radius * CGFloat(sin(angle.radians)))
            VStack(spacing: 2) {
                Text(TimerFormat.clock(module.secondsLeft))
                    .font(.system(size: size * 0.21, weight: .bold, design: .rounded))
                    .monospacedDigit().minimumScaleFactor(0.7).lineLimit(1)
                Button { module.toggle() } label: {
                    Image(systemName: module.isRunning ? "pause.fill" : "play.fill")
                        .font(.system(size: 10)).foregroundStyle(module.isRunning ? Theme.orange : Theme.secondary)
                        .frame(width: 22, height: 16).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(module.controlTitle) timer")
                .notchHelp(module.isRunning ? "Pause timer" : "Start timer")
            }
        }
        .animation(reduceMotion || !module.isRunning ? nil : .linear(duration: 0.5), value: progress)
        .frame(width: size, height: size)
    }
}

// MARK: - Live activity

/// Ring with a timer glyph, shown left of the notch while the timer runs.
struct TimerLiveRing: View {
    @ObservedObject var module: TimerModule

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in ring }
            .accessibilityHidden(true)
    }

    private var ring: some View {
        ZStack {
            Circle().stroke(Color.white.opacity(0.18), lineWidth: 2)
            Circle()
                .trim(from: 0, to: module.progress)
                .stroke(Theme.accent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Image(systemName: "timer")
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(Theme.accent)
        }
        .frame(width: 20, height: 20)
    }
}

/// mm:ss shown right of the notch while the timer runs.
struct TimerLiveClock: View {
    @ObservedObject var module: TimerModule

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            Text(TimerFormat.clock(module.secondsLeft))
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white)
                .accessibilityLabel("\(module.phase.label): \(TimerFormat.clock(module.secondsLeft)) remaining")
        }
    }
}

// MARK: - Dashboard widget

struct TimerWidgetView: View {
    @ObservedObject var module: TimerModule
    @Environment(\.dashboardTitlesWidget) private var titled

    private func stepPreset(_ delta: Int) {
        let all = TimerPreset.allCases
        guard let index = all.firstIndex(of: module.selectedPreset) else { return }
        module.selectPreset(all[(index + delta + all.count) % all.count])
    }

    private func chevrons() -> some View {
        HStack(spacing: 8) {
            Button { stepPreset(-1) } label: { Image(systemName: "chevron.left") }
                .accessibilityLabel("Previous preset")
            Button { stepPreset(1) } label: { Image(systemName: "chevron.right") }
                .accessibilityLabel("Next preset")
        }
        .buttonStyle(.plain)
        .font(.system(size: 9, weight: .bold))
        .foregroundStyle(Theme.secondary)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if !titled {
                HStack(spacing: 6) {
                    Image(systemName: "timer").font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.orange)
                    Text("Pomodoro").font(.system(size: 11, weight: .bold)).lineLimit(1)
                    Spacer(minLength: 0)
                    chevrons()
                }
                .frame(height: 14)
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                TimelineView(.animation(minimumInterval: 1, paused: !module.isRunning)) { _ in
                    Text(TimerFormat.clock(module.secondsLeft))
                        .font(.system(size: 18, weight: .bold)).monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.7)
                }
                Text(module.selectedPreset.title.uppercased())
                    .font(.system(size: 8, weight: .bold)).tracking(0.8).foregroundStyle(Theme.orange).lineLimit(1)
                Spacer(minLength: 0)
                if titled { chevrons() }
            }
            Text(module.isRunning ? "Running" : "Paused")
                .font(.system(size: 10)).foregroundStyle(Theme.secondary)
            HStack(spacing: 10) {
                NotchIconButton(symbol: "arrow.counterclockwise", size: 20, help: "Reset") { module.reset() }
                Button { module.toggle() } label: {
                    Image(systemName: module.isRunning ? "pause.fill" : "play.fill")
                        .font(.system(size: 10, weight: .bold)).foregroundStyle(.black)
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(Theme.orange))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(module.controlTitle) timer")
                NotchIconButton(symbol: "forward.fill", size: 20, help: "Skip this phase") { module.skip() }
                    .disabled(module.mode != .pomodoro || !module.isActive)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

// MARK: - Done overlay

struct TimerDoneView: View {
    let title: String
    let subtitle: String
    let primary: String?
    let onPrimary: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "bell.badge.fill")
                .font(.system(size: 16))
                .foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(subtitle)
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.secondary)
                    .lineLimit(1)
                    .notchHelp(subtitle)
            }
            Spacer(minLength: 8)
            if let primary {
                Button(primary, action: onPrimary).buttonStyle(.borderedProminent).tint(Theme.accent)
            }
            Button("Dismiss", action: onDismiss).buttonStyle(.bordered)
        }
        .padding(.horizontal, 14)
        .controlSize(.small)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Settings

struct TimerSettingsView: View {
    let module: TimerModule
    @AppStorage(prefKey("timer", "focusMinutes")) private var focus = 25
    @AppStorage(prefKey("timer", "shortMinutes")) private var shortBreak = 5
    @AppStorage(prefKey("timer", "longMinutes")) private var longBreak = 15
    @AppStorage(prefKey("timer", "cycles")) private var cycles = 4

    var body: some View {
        Form {
            Section("Pomodoro") {
                Stepper("Focus: \(focus) min", value: $focus, in: 1...120)
                Stepper("Short break: \(shortBreak) min", value: $shortBreak, in: 1...30)
                Stepper("Long break: \(longBreak) min", value: $longBreak, in: 1...60)
                Stepper("Focus sessions before a long break: \(cycles)", value: $cycles, in: 2...8)
            }
            Section {
                Text("Changes apply to the next phase that starts.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onChange(of: [focus, shortBreak, longBreak, cycles]) { module.settingsChanged() }
    }
}
