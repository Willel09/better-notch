import SwiftUI

// STUB — replace with the real implementation.
@MainActor
final class QuickTogglesModule: NotchModule, ObservableObject {
    let id = "toggles"
    let title = "Quick Toggles"
    let symbol = "switch.2"
    let category = ModuleCategory.utilities
    let summary = "Dark mode, hide desktop icons, keep awake, lock screen, empty Trash and more."
    let hasNotchTab = true

    func notchView() -> AnyView { AnyView(Text("Quick Toggles coming soon").foregroundStyle(Theme.secondary)) }
}
