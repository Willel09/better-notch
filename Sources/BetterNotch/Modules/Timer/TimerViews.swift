import SwiftUI

enum TimerFormat {
    /// m:ss (rounds up, so a fresh 1:00 reads 1:00, not 0:59).
    static func clock(_ seconds: TimeInterval) -> String {
        let s = Int(ceil(max(0, seconds)))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

// MARK: - Notch tab

struct TimerTabView: View {
    @ObservedObject var module: TimerModule
    @State private var customMinutes = ""

    var body: some View {
        HStack(spacing: 20) {
            TimerRing(module: module, size: 124)

            VStack(alignment: .leading, spacing: 12) {
                modePicker
                if module.mode == .pomodoro {
                    pomodoroInfo
                } else {
                    countdownPresets
                }
                controls
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var modePicker: some View {
        Picker("Mode", selection: Binding(get: { module.mode }, set: { module.setMode($0) })) {
            Text("Pomodoro").tag(TimerMode.pomodoro)
            Text("Countdown").tag(TimerMode.countdown)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(maxWidth: 240)
    }

    private var pomodoroInfo: some View {
        let cycles = TimerPrefs.cycles
        let filled = module.completedFocus % cycles
        return HStack(spacing: 5) {
            ForEach(0..<cycles, id: \.self) { i in
                Capsule()
                    .fill(i < filled ? Theme.accent : Color.white.opacity(0.14))
                    .frame(width: 16, height: 5)
            }
            Text("\(filled) of \(cycles) focus sessions")
                .font(.system(size: 11)).foregroundStyle(Theme.secondary)
                .padding(.leading, 3)
        }
        .accessibilityElement(children: .combine)
    }

    private var countdownPresets: some View {
        HStack(spacing: 5) {
            ForEach([1, 5, 10, 25], id: \.self) { m in
                TimerPresetChip(label: "\(m) min") { module.startCountdown(minutes: m) }
            }
            TextField("min", text: $customMinutes)
                .textFieldStyle(.plain)
                .multilineTextAlignment(.center)
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 40)
                .padding(.vertical, 5)
                .background(Capsule().fill(Theme.card))
                .overlay(Capsule().stroke(Theme.stroke, lineWidth: 0.5))
                .onSubmit { startCustom() }
            TimerPresetChip(label: "Start", prominent: true) { startCustom() }
                .disabled(Int(customMinutes) == nil)
                .opacity(Int(customMinutes) == nil ? 0.4 : 1)
        }
    }

    private func startCustom() {
        guard let m = Int(customMinutes), m > 0 else { return }
        module.startCountdown(minutes: m)
        customMinutes = ""
    }

    private var controls: some View {
        HStack(spacing: 12) {
            NotchIconButton(symbol: "arrow.counterclockwise", size: 30, help: "Reset") { module.reset() }
            Button { module.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: module.isRunning ? "pause.fill" : "play.fill")
                        .font(.system(size: 13, weight: .bold))
                    Text(module.isRunning ? "Pause" : "Start").font(.system(size: 12, weight: .semibold))
                }
                .foregroundStyle(.black)
                .padding(.horizontal, 16)
                .frame(height: 34)
                .background(Capsule().fill(Theme.accent))
            }
            .buttonStyle(.plain)
            .help(module.isRunning ? "Pause" : "Start")
            if module.mode == .pomodoro {
                NotchIconButton(symbol: "forward.end.fill", size: 30, help: "Skip this phase") { module.skip() }
            }
        }
    }
}

private struct TimerPresetChip: View {
    let label: String
    var prominent = false
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(prominent ? Theme.accent : .white)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(Capsule().fill(hover ? Theme.cardHover : Theme.card))
                .overlay(Capsule().stroke(prominent ? Theme.accent.opacity(0.5) : Theme.stroke, lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

private struct TimerRing: View {
    @ObservedObject var module: TimerModule
    let size: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Circle().stroke(Color.white.opacity(0.09), lineWidth: 8)
            Circle()
                .trim(from: 0, to: module.progress)
                .stroke(Theme.accent, style: StrokeStyle(lineWidth: 8, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(reduceMotion ? nil : .linear(duration: 0.5), value: module.remaining)
            VStack(spacing: 2) {
                Text(module.phase.label.uppercased())
                    .font(.system(size: 9, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(module.isRunning ? Theme.accent : Theme.tertiary)
                Text(TimerFormat.clock(module.remaining))
                    .font(.system(size: size * 0.24, weight: .semibold, design: .rounded))
                    .monospacedDigit()
            }
        }
        .frame(width: size, height: size)
    }
}

// MARK: - Live activity

/// Ring with a timer glyph, shown left of the notch while the timer runs.
struct TimerLiveRing: View {
    @ObservedObject var module: TimerModule

    var body: some View {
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
        Text(TimerFormat.clock(module.remaining))
            .font(.system(size: 12, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(.white)
    }
}

// MARK: - Dashboard widget

struct TimerWidgetView: View {
    @ObservedObject var module: TimerModule

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "timer")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                Text(module.mode == .pomodoro ? module.phase.label : "Countdown")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                NotchIconButton(symbol: module.isRunning ? "pause.fill" : "play.fill", size: 24,
                                help: module.isRunning ? "Pause" : "Start") {
                    module.toggle()
                }
            }
            Spacer(minLength: 0)
            Text(TimerFormat.clock(module.remaining))
                .font(.system(size: 30, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .minimumScaleFactor(0.7).lineLimit(1)
                .foregroundStyle(module.isRunning ? Color.white : Color.white.opacity(0.7))
            NotchBar(value: module.progress, height: 3)
        }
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
            }
            Spacer(minLength: 8)
            if let primary {
                Button(action: onPrimary) {
                    Text(primary)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(Theme.accent))
                }
                .buttonStyle(.plain)
            }
            Button(action: onDismiss) {
                Text("Dismiss")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Theme.card))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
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
        .onChange(of: [focus, shortBreak, longBreak]) { module.settingsChanged() }
    }
}
