import SwiftUI

// STUB — replace with the real implementation.
@MainActor
final class TodayModule: NotchModule, ObservableObject {
    let id = "today"
    let title = "Today"
    let symbol = "sun.horizon.fill"
    let category = ModuleCategory.productivity
    let summary = "Events, reminders and tasks on one timeline for today."
    let hasNotchTab = true

    func notchView() -> AnyView { AnyView(Text("Today coming soon").foregroundStyle(Theme.secondary)) }
}
