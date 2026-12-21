import SwiftUI

// STUB — replace with the real implementation.
@MainActor
final class AIAgentsModule: NotchModule, ObservableObject {
    let id = "aiagents"
    let title = "AI Agents"
    let symbol = "sparkles"
    let category = ModuleCategory.dev
    let summary = "Follow Claude Code, Codex and OpenCode sessions: tokens, cost estimate and live work."
    let hasNotchTab = true

    func notchView() -> AnyView { AnyView(Text("AI Agents coming soon").foregroundStyle(Theme.secondary)) }
}
