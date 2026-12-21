import SwiftUI

// STUB — replace with the real implementation.
@MainActor
final class QuitGuardModule: NotchModule, ObservableObject {
    let id = "quitguard"
    let title = "Quit Guard"
    let symbol = "hand.raised.fill"
    let category = ModuleCategory.windows
    let summary = "Stop accidental ⌘Q and ⌘W: hold or double-press to confirm, per app."
    let hasNotchTab = false

    func notchView() -> AnyView { AnyView(Text("Quit Guard coming soon").foregroundStyle(Theme.secondary)) }
}
