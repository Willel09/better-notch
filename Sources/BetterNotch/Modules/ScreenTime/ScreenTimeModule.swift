import SwiftUI

// STUB — replace with the real implementation.
@MainActor
final class ScreenTimeModule: NotchModule, ObservableObject {
    let id = "screentime"
    let title = "Screen Time"
    let symbol = "hourglass"
    let category = ModuleCategory.productivity
    let summary = "See where your time goes by app and category. Data stays on your Mac."
    let hasNotchTab = true

    func notchView() -> AnyView { AnyView(Text("Screen Time coming soon").foregroundStyle(Theme.secondary)) }
}
