import SwiftUI

// STUB — replace with the real implementation.
@MainActor
final class CodeHostingModule: NotchModule, ObservableObject {
    let id = "codehosting"
    let title = "Pull Requests"
    let symbol = "arrow.triangle.pull"
    let category = ModuleCategory.dev
    let summary = "GitHub pull requests waiting for your review, right in the notch."
    let hasNotchTab = true

    func notchView() -> AnyView { AnyView(Text("Pull Requests coming soon").foregroundStyle(Theme.secondary)) }
}
