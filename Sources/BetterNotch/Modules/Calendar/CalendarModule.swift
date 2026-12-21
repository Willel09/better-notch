import SwiftUI

// STUB — replace with the real implementation.
@MainActor
final class CalendarModule: NotchModule, ObservableObject {
    let id = "calendar"
    let title = "Calendar"
    let symbol = "calendar"
    let category = ModuleCategory.productivity
    let summary = "Upcoming events and reminders with countdowns to your next meeting."
    let hasNotchTab = true

    func notchView() -> AnyView { AnyView(Text("Calendar coming soon").foregroundStyle(Theme.secondary)) }
}
