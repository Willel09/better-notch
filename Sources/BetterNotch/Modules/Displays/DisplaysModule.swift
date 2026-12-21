import SwiftUI

// STUB — replace with the real implementation.
@MainActor
final class DisplaysModule: NotchModule, ObservableObject {
    let id = "displays"
    let title = "Displays"
    let symbol = "sun.max.fill"
    let category = ModuleCategory.system
    let summary = "Brightness for every display, software dimming below the minimum, and a brightness HUD."
    let hasNotchTab = true

    func notchView() -> AnyView { AnyView(Text("Displays coming soon").foregroundStyle(Theme.secondary)) }
}
