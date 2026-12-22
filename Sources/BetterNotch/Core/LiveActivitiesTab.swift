import SwiftUI

/// Built-in tab that manages the collapsed strip: which live activity is focused and whether
/// persistent activities rotate. Lives in Core because it only talks to `LiveActivityCenter`.
@MainActor
final class LiveActivitiesModule: NotchModule, ObservableObject {
    let id = "liveactivities"
    let title = "Live Activities"
    let symbol = "bolt.fill"
    let category = ModuleCategory.notch
    let summary = "See everything that wants the strip beside the notch, focus one, or rotate through them."
    var hasNotchTab: Bool { true }
    var preferredHeight: CGFloat { 172 }
    /// Empty (auto-hidden tab) while nothing persistent is running.
    var tabIsEmpty: Bool { LiveActivityCenter.shared.persistent.isEmpty }

    func notchView() -> AnyView { AnyView(LiveActivitiesNotchView()) }
    func settingsView() -> AnyView? { AnyView(LiveActivitiesSettingsView()) }

    func quickActions() -> [QuickAction] {
        [
            QuickAction(id: "liveactivities.unfocus", title: "Unfocus Live Activity", symbol: "bolt.slash", keywords: ["live", "activity", "strip"]) {
                LiveActivityCenter.shared.focus(nil)
            },
            QuickAction(id: "liveactivities.toggle", title: "Live Activities Beside the Notch", symbol: "bolt.fill", keywords: ["live", "strip"],
                        isOn: { AppSettings.shared.showLiveActivities }) {
                AppSettings.shared.showLiveActivities.toggle()
            },
        ]
    }
}

enum LiveActivityFormat {
    static func rotation(_ s: Double) -> String { s <= 0 ? "Off" : s < 60 ? "\(Int(s))s" : "\(Int(s / 60))m" }
}

private struct LiveActivitiesNotchView: View {
    @ObservedObject private var center = LiveActivityCenter.shared
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        let list = center.persistent
        let current = settings.showLiveActivities ? center.current : nil
        VStack(alignment: .leading, spacing: 8) {
            NotchHeader("Live Activities", subtitle: list.isEmpty ? "none running" : "\(list.count) active") {
                if !settings.showLiveActivities { NotchChip("Hidden", symbol: "eye.slash", tint: Theme.orange) { settings.showLiveActivities = true } }
            } trailing: {
                if center.focusedID != nil {
                    NotchChip(center.focusIsStale ? "Clear Focus · ended" : "Clear Focus", symbol: "pin.slash") { center.focus(nil) }
                        .help(center.focusIsStale ? "The focused activity is not running" : "Let priority or rotation decide again")
                }
                Menu {
                    ForEach(LiveActivityCenter.rotationChoices, id: \.self) { s in
                        Button { center.setRotation(s) } label: {
                            if s == center.rotationSeconds { Label(s == 0 ? "Don't rotate" : "Every \(LiveActivityFormat.rotation(s))", systemImage: "checkmark") }
                            else { Text(s == 0 ? "Don't rotate" : "Every \(LiveActivityFormat.rotation(s))") }
                        }
                    }
                } label: {
                    NotchChip("Rotation \(LiveActivityFormat.rotation(center.rotationSeconds))", symbol: "arrow.triangle.2.circlepath", chevron: true)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("Cycle through running activities")
                NotchIconButton(symbol: settings.showLiveActivities ? "eye" : "eye.slash", size: 22,
                                help: settings.showLiveActivities ? "Hide live activities" : "Show live activities") {
                    settings.showLiveActivities.toggle()
                }
            }
            HStack(alignment: .top, spacing: 14) {
                currentPane(current).frame(width: 210)
                NotchVDivider()
                VStack(alignment: .leading, spacing: 6) {
                    NotchLabel(text: "Activities")
                    if list.isEmpty {
                        Text("Nothing is running. Media, timers, downloads and more appear here while they are active.")
                            .font(.system(size: 11)).foregroundStyle(Theme.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    } else {
                        ScrollView(.vertical, showsIndicators: false) {
                            VStack(spacing: 4) {
                                ForEach(list) { a in row(a, showing: current?.id == a.id) }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .frame(maxHeight: .infinity, alignment: .top)
        }
    }

    @ViewBuilder private func currentPane(_ a: LiveActivity?) -> some View {
        VStack(spacing: 6) {
            if let a {
                Image(systemName: center.symbol(a))
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 46, height: 46)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.card))
                Text(center.title(a)).font(.system(size: 14, weight: .bold)).lineLimit(1)
                if let s = a.subtitle { Text(s).font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.blue).lineLimit(1) }
                // Live preview of what the collapsed strip shows.
                HStack(spacing: 0) {
                    a.leading.lineLimit(1).frame(width: 70, alignment: .leading).clipped()
                    Spacer(minLength: 16)
                    a.trailing.lineLimit(1).frame(width: 70, alignment: .trailing).clipped()
                }
                .padding(.horizontal, 8)
                .frame(height: 26)
                .background(Capsule().fill(Color.black))
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.1), lineWidth: 0.5))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                Text(center.effectiveFocusID == a.id ? "Focused" : (center.rotationSeconds > 0 ? "Rotating every \(LiveActivityFormat.rotation(center.rotationSeconds))" : "Showing in the notch"))
                    .font(.system(size: 9, weight: .medium)).foregroundStyle(Theme.tertiary)
            } else {
                Image(systemName: "bolt.slash")
                    .font(.system(size: 20, weight: .semibold)).foregroundStyle(Theme.tertiary)
                    .frame(width: 46, height: 46)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.card))
                Text(settings.showLiveActivities ? "Strip is empty" : "Live activities hidden").font(.system(size: 13, weight: .bold))
                Text("The notch stays plain black.").font(.system(size: 10)).foregroundStyle(Theme.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func row(_ a: LiveActivity, showing: Bool) -> some View {
        let focused = center.focusedID == a.id
        return NotchRow(selected: showing) {
            HStack(spacing: 10) {
                Image(systemName: center.symbol(a))
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 28, height: 28)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.card))
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(center.title(a)).font(.system(size: 11, weight: .bold)).lineLimit(1)
                        if showing { Text("Notch").font(.system(size: 9, weight: .medium)).foregroundStyle(Theme.tertiary) }
                    }
                    Text(a.subtitle ?? (showing ? "Showing now" : "Running"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(showing ? Theme.blue : Theme.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 6)
                NotchPillButton(title: focused ? "Unfocus" : "Focus", prominent: !focused) {
                    center.focus(focused ? nil : a.id)
                }
                .accessibilityLabel(focused ? "Unfocus \(center.title(a))" : "Focus \(center.title(a))")
            }
        }
    }
}

private struct LiveActivitiesSettingsView: View {
    @ObservedObject private var center = LiveActivityCenter.shared
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        Form {
            Section {
                Toggle("Show live activities beside the notch", isOn: $settings.showLiveActivities)
                Picker("Rotate running activities", selection: Binding(get: { center.rotationSeconds }, set: { center.setRotation($0) })) {
                    ForEach(LiveActivityCenter.rotationChoices, id: \.self) { s in
                        Text(s == 0 ? "Off (highest priority wins)" : "Every \(LiveActivityFormat.rotation(s))").tag(s)
                    }
                }
            } footer: {
                Text("Short notices (volume, device connected, finished downloads) always show briefly on top.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Running now") {
                let list = center.persistent
                if list.isEmpty {
                    Text("Nothing is running right now.").foregroundStyle(.secondary)
                }
                ForEach(list) { a in
                    let focused = center.focusedID == a.id
                    HStack {
                        Label(center.title(a), systemImage: center.symbol(a))
                        if let s = a.subtitle { Text(s).foregroundStyle(.secondary).lineLimit(1) }
                        Spacer()
                        Button(focused ? "Unfocus" : "Focus") { center.focus(focused ? nil : a.id) }
                    }
                }
                if center.focusIsStale {
                    HStack {
                        Text("Focused activity is not running.").foregroundStyle(.secondary)
                        Spacer()
                        Button("Clear Focus") { center.focus(nil) }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}
