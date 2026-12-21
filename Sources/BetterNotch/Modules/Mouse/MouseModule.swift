import SwiftUI

// STUB — replace with the real implementation.
@MainActor
final class MouseModule: NotchModule, ObservableObject {
    let id = "mouse"
    let title = "Mouse"
    let symbol = "computermouse.fill"
    let category = ModuleCategory.windows
    let summary = "Mouse-only scroll direction, linear and smooth scrolling, side buttons for back/forward."
    let hasNotchTab = false

    func notchView() -> AnyView { AnyView(Text("Mouse coming soon").foregroundStyle(Theme.secondary)) }
}
