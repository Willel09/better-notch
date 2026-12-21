import SwiftUI

// STUB — replace with the real implementation.
@MainActor
final class SnippetsModule: NotchModule, ObservableObject {
    let id = "snippets"
    let title = "Snippets"
    let symbol = "text.badge.plus"
    let category = ModuleCategory.files
    let summary = "Type a short trigger, get the full text. Date, time and clipboard variables."
    let hasNotchTab = true

    func notchView() -> AnyView { AnyView(Text("Snippets coming soon").foregroundStyle(Theme.secondary)) }
}
