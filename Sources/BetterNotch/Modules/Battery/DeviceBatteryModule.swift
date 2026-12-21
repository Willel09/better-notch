import SwiftUI

// STUB — replace with the real implementation.
@MainActor
final class DeviceBatteryModule: NotchModule, ObservableObject {
    let id = "battery"
    let title = "Devices"
    let symbol = "airpodspro"
    let category = ModuleCategory.system
    let summary = "Battery levels of AirPods, mice, keyboards and more, with a banner when they connect."
    let hasNotchTab = false

    func notchView() -> AnyView { AnyView(Text("Devices coming soon").foregroundStyle(Theme.secondary)) }
}
