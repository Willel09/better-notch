import SwiftUI

// STUB — replace with the real implementation.
@MainActor
final class SystemMonitorModule: NotchModule, ObservableObject {
    let id = "system"
    let title = "System"
    let symbol = "cpu"
    let category = ModuleCategory.system
    let summary = "CPU, memory, disk, network and battery at a glance, with history graphs."
    let hasNotchTab = true

    func notchView() -> AnyView { AnyView(Text("System coming soon").foregroundStyle(Theme.secondary)) }
}
