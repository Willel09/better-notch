import SwiftUI

// STUB — replace with the real implementation.
@MainActor
final class WindowSnapModule: NotchModule, ObservableObject {
    let id = "windowsnap"
    let title = "Window Snap"
    let symbol = "rectangle.split.2x1.fill"
    let category = ModuleCategory.windows
    let summary = "Drag a window to the top to snap it into halves, thirds or quarters. Shortcuts too."
    let hasNotchTab = false

    func notchView() -> AnyView { AnyView(Text("Window Snap coming soon").foregroundStyle(Theme.secondary)) }
}
