import SwiftUI

// STUB — replace with the real implementation.
@MainActor
final class DropActionsModule: NotchModule, ObservableObject {
    let id = "dropactions"
    let title = "Drop Actions"
    let symbol = "square.and.arrow.down.on.square.fill"
    let category = ModuleCategory.files
    let summary = "Drop files on the notch to AirDrop, zip, convert, move or trash them."
    let hasNotchTab = false

    func notchView() -> AnyView { AnyView(Text("Drop Actions coming soon").foregroundStyle(Theme.secondary)) }
}
