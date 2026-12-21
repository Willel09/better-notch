import SwiftUI

// STUB — replace with the real implementation.
@MainActor
final class ClipboardModule: NotchModule, ObservableObject {
    let id = "clipboard"
    let title = "Clipboard"
    let symbol = "doc.on.clipboard.fill"
    let category = ModuleCategory.files
    let summary = "Searchable clipboard history with pins, plain-text paste and link cleaning."
    let hasNotchTab = true

    func notchView() -> AnyView { AnyView(Text("Clipboard coming soon").foregroundStyle(Theme.secondary)) }
}
