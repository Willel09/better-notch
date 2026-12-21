import SwiftUI

/// Home tab: a row of widgets contributed by other installed modules.
/// Reference implementation of the NotchModule contract.
@MainActor
final class DashboardModule: NotchModule, ObservableObject {
    let id = "dashboard"
    let title = "Dashboard"
    let symbol = "square.grid.2x2.fill"
    let category = ModuleCategory.notch
    let summary = "Home tab with widgets from your other features. Pick and order them in settings."
    let hasNotchTab = true
    let preferredHeight: CGFloat = 130

    /// Ordered module ids whose widget is shown. Empty = automatic.
    @AppStorage(prefKey("dashboard", "widgets")) private var widgetCSV = ""
    @AppStorage(prefKey("dashboard", "maxWidgets")) var maxWidgets = 4

    var chosenIDs: [String] {
        get { widgetCSV.split(separator: ",").map(String.init) }
        set { widgetCSV = newValue.joined(separator: ","); objectWillChange.send() }
    }

    func widgetModules() -> [NotchModule] {
        let reg = ModuleRegistry.shared
        let candidates = reg.enabled.filter { $0.id != id && $0.widgetView() != nil }
        let chosen = chosenIDs.compactMap { cid in candidates.first { $0.id == cid } }
        let list = chosen.isEmpty ? candidates : chosen
        return Array(list.prefix(maxWidgets))
    }

    func notchView() -> AnyView { AnyView(DashboardView(module: self)) }

    func settingsView() -> AnyView? { AnyView(DashboardSettings(module: self)) }
}

private struct DashboardView: View {
    @ObservedObject var module: DashboardModule
    @ObservedObject var registry = ModuleRegistry.shared
    var body: some View {
        let mods = module.widgetModules()
        if mods.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: "square.grid.2x2").font(.system(size: 22)).foregroundStyle(Theme.accent)
                Text("Install features with widgets to fill your dashboard.").font(.system(size: 12)).foregroundStyle(Theme.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            HStack(spacing: 10) {
                ForEach(mods, id: \.id) { m in
                    NotchCard(padding: 10) { m.widgetView() }
                        .onTapGesture(count: 2) { Notch.open(tab: m.id) }
                }
            }
        }
    }
}

private struct DashboardSettings: View {
    @ObservedObject var module: DashboardModule
    @ObservedObject var registry = ModuleRegistry.shared
    var body: some View {
        let candidates = registry.enabled.filter { $0.id != module.id && $0.widgetView() != nil }
        Form {
            Stepper("Widgets shown: \(module.maxWidgets)", value: $module.maxWidgets, in: 1...6)
            Section("Widgets (leave all off for automatic)") {
                ForEach(candidates, id: \.id) { m in
                    Toggle(isOn: Binding(get: { module.chosenIDs.contains(m.id) }, set: { on in
                        var ids = module.chosenIDs
                        if on { ids.append(m.id) } else { ids.removeAll { $0 == m.id } }
                        module.chosenIDs = ids
                    })) { Label(m.title, systemImage: m.symbol) }
                }
            }
        }
        .formStyle(.grouped)
    }
}
