import SwiftUI

// STUB — replace with the real implementation.
@MainActor
final class CleaningModule: NotchModule, ObservableObject {
    let id = "cleaning"
    let title = "Cleaning Mode"
    let symbol = "sparkles.rectangle.stack"
    let category = ModuleCategory.utilities
    let summary = "Lock the keyboard and trackpad clicks while you wipe your Mac."
    let hasNotchTab = false

    func notchView() -> AnyView { AnyView(Text("Cleaning Mode coming soon").foregroundStyle(Theme.secondary)) }
}
