import SwiftUI

// STUB — replace with the real implementation.
@MainActor
final class MediaModule: NotchModule, ObservableObject {
    let id = "media"
    let title = "Media"
    let symbol = "play.circle.fill"
    let category = ModuleCategory.media
    let summary = "Now playing from Spotify, Apple Music and more, with artwork, controls, lyrics and a live visualizer."
    let hasNotchTab = true

    func notchView() -> AnyView { AnyView(Text("Media coming soon").foregroundStyle(Theme.secondary)) }
}
