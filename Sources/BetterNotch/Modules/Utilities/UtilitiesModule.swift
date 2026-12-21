import SwiftUI

// STUB — replace with the real implementation.
@MainActor
final class UtilitiesModule: NotchModule, ObservableObject {
    let id = "utilities"
    let title = "App Tools"
    let symbol = "wrench.and.screwdriver.fill"
    let category = ModuleCategory.utilities
    let summary = "Uninstaller, cache cleaner, port manager and quit-all in one place."
    let hasNotchTab = true

    func notchView() -> AnyView { AnyView(Text("App Tools coming soon").foregroundStyle(Theme.secondary)) }
}
