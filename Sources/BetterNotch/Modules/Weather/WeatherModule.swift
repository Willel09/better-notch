import SwiftUI

// STUB — replace with the real implementation.
@MainActor
final class WeatherModule: NotchModule, ObservableObject {
    let id = "weather"
    let title = "Weather"
    let symbol = "cloud.sun.fill"
    let category = ModuleCategory.productivity
    let summary = "Live forecast from Open-Meteo. No API key needed."
    let hasNotchTab = true

    func notchView() -> AnyView { AnyView(Text("Weather coming soon").foregroundStyle(Theme.secondary)) }
}
