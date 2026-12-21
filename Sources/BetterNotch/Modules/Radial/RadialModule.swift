import SwiftUI

// STUB — replace with the real implementation.
@MainActor
final class RadialModule: NotchModule, ObservableObject {
    let id = "radial"
    let title = "Radial Menu"
    let symbol = "circle.circle"
    let category = ModuleCategory.utilities
    let summary = "A customizable wheel of apps and actions around your pointer."
    let hasNotchTab = false

    func notchView() -> AnyView { AnyView(Text("Radial Menu coming soon").foregroundStyle(Theme.secondary)) }
}
