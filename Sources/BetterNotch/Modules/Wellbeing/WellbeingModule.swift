import SwiftUI

// STUB — replace with the real implementation.
@MainActor
final class WellbeingModule: NotchModule, ObservableObject {
    let id = "wellbeing"
    let title = "Wellbeing"
    let symbol = "heart.fill"
    let category = ModuleCategory.productivity
    let summary = "Break, water and 20-20-20 eye-rest reminders with daily rings."
    let hasNotchTab = true

    func notchView() -> AnyView { AnyView(Text("Wellbeing coming soon").foregroundStyle(Theme.secondary)) }
}
