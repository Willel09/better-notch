import SwiftUI

// STUB — replace with the real implementation.
@MainActor
final class MixerModule: NotchModule, ObservableObject {
    let id = "mixer"
    let title = "Sound"
    let symbol = "slider.horizontal.3"
    let category = ModuleCategory.media
    let summary = "Output and input switching, per-device volume and mic mute."
    let hasNotchTab = true

    func notchView() -> AnyView { AnyView(Text("Sound coming soon").foregroundStyle(Theme.secondary)) }
}
