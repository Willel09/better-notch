import SwiftUI

// STUB — replace with the real implementation.
@MainActor
final class ShelfModule: NotchModule, ObservableObject {
    let id = "shelf"
    let title = "Shelf"
    let symbol = "tray.full.fill"
    let category = ModuleCategory.files
    let summary = "Park files in the notch and drag them out later."
    let hasNotchTab = true

    func notchView() -> AnyView { AnyView(Text("Shelf coming soon").foregroundStyle(Theme.secondary)) }
}
