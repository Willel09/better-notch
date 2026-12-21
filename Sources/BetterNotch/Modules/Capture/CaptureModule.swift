import SwiftUI

// STUB — replace with the real implementation.
@MainActor
final class CaptureModule: NotchModule, ObservableObject {
    let id = "capture"
    let title = "Capture"
    let symbol = "viewfinder"
    let category = ModuleCategory.utilities
    let summary = "Color picker, text from screen (OCR), QR reading and quick screenshots."
    let hasNotchTab = false

    func notchView() -> AnyView { AnyView(Text("Capture coming soon").foregroundStyle(Theme.secondary)) }
}
