import SwiftUI

// STUB — replace with the real implementation.
@MainActor
final class UpdatesModule: NotchModule, ObservableObject {
    let id = "updates"
    let title = "App Updates"
    let symbol = "arrow.down.app.fill"
    let category = ModuleCategory.utilities
    let summary = "See updates for App Store, Homebrew and Sparkle apps in one list."
    let hasNotchTab = true

    func notchView() -> AnyView { AnyView(Text("App Updates coming soon").foregroundStyle(Theme.secondary)) }
}
