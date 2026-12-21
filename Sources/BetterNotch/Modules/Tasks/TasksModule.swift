import SwiftUI

// STUB — replace with the real implementation.
@MainActor
final class TasksModule: NotchModule, ObservableObject {
    let id = "tasks"
    let title = "Tasks"
    let symbol = "checklist"
    let category = ModuleCategory.productivity
    let summary = "Quick to-dos in the notch, synced with macOS Reminders."
    let hasNotchTab = true

    func notchView() -> AnyView { AnyView(Text("Tasks coming soon").foregroundStyle(Theme.secondary)) }
}
