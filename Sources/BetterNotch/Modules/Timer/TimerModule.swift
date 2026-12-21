import SwiftUI

// STUB — replace with the real implementation.
@MainActor
final class TimerModule: NotchModule, ObservableObject {
    let id = "timer"
    let title = "Focus Timer"
    let symbol = "timer"
    let category = ModuleCategory.productivity
    let summary = "Pomodoro and countdown timers with a live activity and a done overlay."
    let hasNotchTab = true

    func notchView() -> AnyView { AnyView(Text("Focus Timer coming soon").foregroundStyle(Theme.secondary)) }
}
