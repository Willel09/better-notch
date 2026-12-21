import SwiftUI

// STUB — replace with the real implementation.
@MainActor
final class SwitcherModule: NotchModule, ObservableObject {
    let id = "switcher"
    let title = "App Switcher"
    let symbol = "rectangle.on.rectangle"
    let category = ModuleCategory.windows
    let summary = "Switch windows with live previews and search on ⌥Tab."
    let hasNotchTab = false

    func notchView() -> AnyView { AnyView(Text("App Switcher coming soon").foregroundStyle(Theme.secondary)) }
}
