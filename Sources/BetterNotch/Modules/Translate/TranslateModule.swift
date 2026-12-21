import SwiftUI

// STUB — replace with the real implementation.
@MainActor
final class TranslateModule: NotchModule, ObservableObject {
    let id = "translate"
    let title = "Translate"
    let symbol = "character.bubble.fill"
    let category = ModuleCategory.dev
    let summary = "Translate text with OpenAI or a local Ollama model."
    let hasNotchTab = true

    func notchView() -> AnyView { AnyView(Text("Translate coming soon").foregroundStyle(Theme.secondary)) }
}
