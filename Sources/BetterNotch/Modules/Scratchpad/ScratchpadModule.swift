import SwiftUI

// STUB — replace with the real implementation.
@MainActor
final class ScratchpadModule: NotchModule, ObservableObject {
    let id = "scratchpad"
    let title = "Scratchpad"
    let symbol = "note.text"
    let category = ModuleCategory.productivity
    let summary = "Autosaved notes in tabs, right in the notch."
    let hasNotchTab = true

    func notchView() -> AnyView { AnyView(Text("Scratchpad coming soon").foregroundStyle(Theme.secondary)) }
}
