import SwiftUI

// STUB — replace with the real implementation.
@MainActor
final class HomebrewModule: NotchModule, ObservableObject {
    let id = "homebrew"
    let title = "Homebrew"
    let symbol = "mug.fill"
    let category = ModuleCategory.utilities
    let summary = "Search, install, update and remove formulae and casks without a terminal."
    let hasNotchTab = true

    func notchView() -> AnyView { AnyView(Text("Homebrew coming soon").foregroundStyle(Theme.secondary)) }
}
