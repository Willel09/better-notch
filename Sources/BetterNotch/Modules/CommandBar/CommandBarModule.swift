import SwiftUI

// STUB — replace with the real implementation.
@MainActor
final class CommandBarModule: NotchModule, ObservableObject {
    let id = "commandbar"
    let title = "Command Bar"
    let symbol = "command"
    let category = ModuleCategory.utilities
    let summary = "Search apps, actions and the clipboard from one field. Calculator built in."
    let hasNotchTab = false

    func notchView() -> AnyView { AnyView(Text("Command Bar coming soon").foregroundStyle(Theme.secondary)) }
}
