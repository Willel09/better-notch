import SwiftUI

// STUB — replace with the real implementation.
@MainActor
final class HUDModule: NotchModule, ObservableObject {
    let id = "hud"
    let title = "Volume HUD"
    let symbol = "speaker.wave.2.fill"
    let category = ModuleCategory.media
    let summary = "Shows volume and output changes beside the notch."
    let hasNotchTab = false

    func notchView() -> AnyView { AnyView(Text("Volume HUD coming soon").foregroundStyle(Theme.secondary)) }
}
