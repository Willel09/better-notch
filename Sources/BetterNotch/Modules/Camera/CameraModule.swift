import SwiftUI

// STUB — replace with the real implementation.
@MainActor
final class CameraModule: NotchModule, ObservableObject {
    let id = "camera"
    let title = "Mirror"
    let symbol = "camera.fill"
    let category = ModuleCategory.utilities
    let summary = "Check your camera in the notch before a call."
    let hasNotchTab = true

    func notchView() -> AnyView { AnyView(Text("Mirror coming soon").foregroundStyle(Theme.secondary)) }
}
