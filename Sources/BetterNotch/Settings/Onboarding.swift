import AppKit
import Combine
import SwiftUI

// MARK: - Window

/// First-run onboarding: welcome, pick a setup, grant permissions, finish.
@MainActor
enum OnboardingWindow {
    private static var window: NSWindow?
    private static var closeDelegate: OnboardingCloseDelegate?

    static func show() {
        if let window {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                         styleMask: [.titled, .closable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.title = "Welcome to Better Notch"
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.isMovableByWindowBackground = true
        w.isReleasedWhenClosed = false
        let delegate = OnboardingCloseDelegate()
        w.delegate = delegate
        w.contentView = NSHostingView(rootView: OnboardingFlow(rerun: UserDefaults.standard.bool(forKey: "core.onboarded"),
                                                               close: { [weak w] in w?.close() }))
        w.center()
        closeDelegate = delegate
        window = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    fileprivate static func releaseWindow() {
        // Marked done only once the tour was actually seen through or closed, not when it was shown
        // (quitting mid-tour shows it again next launch).
        UserDefaults.standard.set(true, forKey: "core.onboarded")
        window = nil
        closeDelegate = nil
    }
}

@MainActor
private final class OnboardingCloseDelegate: NSObject, NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        // Release on the next turn so the window is not deallocated mid-close.
        Task { @MainActor in OnboardingWindow.releaseWindow() }
    }
}

// MARK: - Presets

private enum OnboardingPreset: String, CaseIterable, Identifiable {
    case current, essentials, developer, everything

    var id: String { rawValue }

    static func choices(rerun: Bool) -> [OnboardingPreset] { rerun ? allCases : [.essentials, .developer, .everything] }

    var title: String {
        switch self {
        case .current: return "Keep current"
        case .essentials: return "Essentials"
        case .developer: return "Developer"
        case .everything: return "Everything"
        }
    }

    var subtitle: String {
        switch self {
        case .current: return "Leave your installed features exactly as they are."
        case .essentials: return "Media, calendar, weather and the everyday basics."
        case .developer: return "Essentials plus AI agents, code hosting and a command bar."
        case .everything: return "Every module, except the camera mirror."
        }
    }

    var symbol: String {
        switch self {
        case .current: return "checkmark.seal"
        case .essentials: return "square.grid.2x2"
        case .developer: return "hammer"
        case .everything: return "sparkles"
        }
    }

    @MainActor
    var moduleIDs: [String] {
        switch self {
        case .current: return ModuleRegistry.shared.all.map(\.id).filter { ModuleRegistry.shared.isEnabled($0) }
        case .essentials: return ModulePresets.essentials
        case .developer: return ModulePresets.developer
        case .everything: return ModulePresets.everything
        }
    }

    @MainActor
    var modules: [NotchModule] { moduleIDs.compactMap { ModuleRegistry.shared.module($0) } }
}

// MARK: - Flow

private struct OnboardingFlow: View {
    let rerun: Bool
    let close: () -> Void

    @ObservedObject private var registry = ModuleRegistry.shared
    @State private var step = 0
    @State private var preset: OnboardingPreset
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(rerun: Bool, close: @escaping () -> Void) {
        self.rerun = rerun
        self.close = close
        _preset = State(initialValue: rerun ? .current : .essentials)
    }

    private let stepCount = 4

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                switch step {
                case 0: OnboardingWelcomeStep()
                case 1: OnboardingPresetStep(selection: $preset, choices: OnboardingPreset.choices(rerun: rerun))
                case 2: OnboardingPermissionsStep()
                default: OnboardingDoneStep(close: close)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .transition(.opacity)
            .id(step)

            footer
        }
        .padding(.top, 28)
        .padding(.horizontal, 32)
        .padding(.bottom, 20)
        .frame(width: 640, height: 480)
        .tint(Theme.accent)
    }

    private var footer: some View {
        HStack {
            Button("Back") { go(to: step - 1) }
                .buttonStyle(.bordered)
                .opacity(step > 0 && step < stepCount - 1 ? 1 : 0)
                .disabled(step == 0 || step == stepCount - 1)
                .accessibilityHidden(step == 0 || step == stepCount - 1)

            Spacer()

            HStack(spacing: 6) {
                ForEach(0..<stepCount, id: \.self) { i in
                    Capsule()
                        .fill(i == step ? Theme.accent : Color.secondary.opacity(0.3))
                        .frame(width: i == step ? 18 : 6, height: 6)
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: step)
                }
            }
            .accessibilityLabel("Step \(step + 1) of \(stepCount)")

            Spacer()

            if step < stepCount - 1 {
                Button("Continue") { advance() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            } else {
                // Finish lives inside the Done step; keep the footer width balanced.
                Color.clear.frame(width: 80, height: 1)
            }
        }
        .frame(height: 32)
    }

    private func advance() {
        if step == 1 { applyPreset(preset) }
        go(to: step + 1)
    }

    private func go(to target: Int) {
        guard (0..<stepCount).contains(target) else { return }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { step = target }
    }

    private func applyPreset(_ preset: OnboardingPreset) {
        guard preset != .current else { return }
        registry.apply(preset: preset.moduleIDs)
    }
}

// MARK: - Step 1: Welcome

private struct OnboardingWelcomeStep: View {
    var body: some View {
        VStack(spacing: 16) {
            appIcon
                .frame(width: 96, height: 96)
                .shadow(color: .black.opacity(0.15), radius: 10, y: 4)

            VStack(spacing: 6) {
                Text("Better Notch")
                    .font(.system(size: 30, weight: .bold))
                Text("Your notch, plus a toolbox.")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 12) {
                OnboardingBenefit(symbol: "capsule.fill",
                                  title: "Live activities",
                                  detail: "Music, timers and battery stay visible beside the notch.")
                OnboardingBenefit(symbol: "square.grid.2x2.fill",
                                  title: "A modular toolbox",
                                  detail: "Switch on only the tools you use. Anything off never starts.")
                OnboardingBenefit(symbol: "lock.fill",
                                  title: "Local-first privacy",
                                  detail: "Works on your Mac first. Nothing leaves it unless a feature needs it.")
            }
            .padding(.top, 8)
            .frame(maxWidth: 420, alignment: .leading)
        }
        .multilineTextAlignment(.center)
    }

    @ViewBuilder private var appIcon: some View {
        if let icon = NSApp.applicationIconImage {
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
        } else {
            Image(systemName: "capsule.fill")
                .font(.system(size: 64))
                .foregroundStyle(Theme.accent)
        }
    }
}

private struct OnboardingBenefit: View {
    let symbol: String
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Theme.accent)
                .frame(width: 32, height: 32)
                .background(RoundedRectangle(cornerRadius: 9).fill(Theme.accent.opacity(0.14)))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - Step 2: Pick a setup

private struct OnboardingPresetStep: View {
    @Binding var selection: OnboardingPreset
    let choices: [OnboardingPreset]

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Pick a setup").font(.title2.bold())
                Text("You can change any module later in Settings.")
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 12) {
                ForEach(choices) { preset in
                    OnboardingPresetCard(preset: preset, isSelected: preset == selection) {
                        selection = preset
                    }
                }
            }

            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 44), spacing: 10)], alignment: .leading, spacing: 10) {
                    ForEach(selection.modules, id: \.id) { module in
                        Image(systemName: module.symbol)
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(Theme.accent)
                            .frame(width: 44, height: 44)
                            .background(RoundedRectangle(cornerRadius: 11).fill(Color.secondary.opacity(0.12)))
                            .help(module.title)
                            .accessibilityLabel(module.title)
                    }
                }
                .padding(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 130)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct OnboardingPresetCard: View {
    let preset: OnboardingPreset
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Image(systemName: preset.symbol)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                    Spacer()
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 15))
                        .foregroundStyle(isSelected ? Theme.accent : Color.secondary.opacity(0.5))
                }
                Text(preset.title).font(.headline)
                Text(preset.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Text("\(preset.moduleIDs.count) features")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 150, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: 14)
                    .fill(isSelected ? Theme.accent.opacity(0.10) : Color.secondary.opacity(0.08))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(isSelected ? Theme.accent : Color.clear, lineWidth: 2)
            )
            .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Step 3: Permissions

private struct OnboardingPermissionsStep: View {
    @State private var granted: [PermissionKind: Bool] = [:]
    @State private var needed: [(kind: PermissionKind, users: [String])] = []

    private let ticker = Timer.publish(every: 1.5, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Permissions").font(.title2.bold())
                Text("Only what your chosen modules need. Every permission is optional.")
                    .foregroundStyle(.secondary)
            }

            if needed.isEmpty {
                Text("None of the enabled modules need a permission.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 10) {
                        ForEach(needed, id: \.kind) { item in
                            OnboardingPermissionRow(kind: item.kind,
                                                    users: item.users,
                                                    isGranted: granted[item.kind] ?? false) {
                                Permissions.request(item.kind)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear(perform: refresh)
        .onReceive(ticker) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .permissionsChanged)) { _ in refresh() }
    }

    private func refresh() {
        let map = Permissions.needed()
        needed = PermissionKind.allCases.compactMap { kind in
            guard let users = map[kind] else { return nil }
            return (kind: kind, users: users)
        }
        var status: [PermissionKind: Bool] = [:]
        for item in needed { status[item.kind] = Permissions.isGranted(item.kind) }
        granted = status
    }
}

private struct OnboardingPermissionRow: View {
    let kind: PermissionKind
    let users: [String]
    let isGranted: Bool
    let onGrant: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: Self.symbol(for: kind))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Theme.accent)
                .frame(width: 32, height: 32)
                .background(RoundedRectangle(cornerRadius: 9).fill(Theme.accent.opacity(0.14)))

            VStack(alignment: .leading, spacing: 2) {
                Text(Permissions.title(kind)).font(.headline)
                Text(Permissions.explanation(kind))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Used by " + users.joined(separator: ", "))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            Spacer(minLength: 12)

            if isGranted {
                Label("Granted", systemImage: "checkmark.circle.fill")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.green)
                    .labelStyle(.titleAndIcon)
            } else {
                Button("Grant", action: onGrant)
                    .buttonStyle(.bordered)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.08)))
    }

    private static func symbol(for kind: PermissionKind) -> String {
        switch kind {
        case .accessibility: return "accessibility"
        case .calendars: return "calendar"
        case .reminders: return "checklist"
        case .automation: return "gearshape.2"
        case .screenRecording: return "record.circle"
        case .fullDiskAccess: return "externaldrive"
        case .location: return "location"
        case .camera: return "camera"
        case .bluetooth: return "dot.radiowaves.left.and.right"
        }
    }
}

// MARK: - Step 4: Done

private struct OnboardingDoneStep: View {
    let close: () -> Void

    @ObservedObject private var settings = AppSettings.shared
    private var hasNotch: Bool { NSScreen.screens.contains { $0.safeAreaInsets.top > 0 } }

    var body: some View {
        VStack(spacing: 20) {
            VStack(spacing: 6) {
                Text(settings.openTrigger == .hover ? "Hover the notch to open it" : "Click the notch to open it")
                    .font(.title2.bold())
                Text(hasNotch ? "It lives around your Mac's camera, at the top center of the screen."
                              : "Your Mac has no notch, so Better Notch draws one at the top center of the screen.")
                    .foregroundStyle(.secondary)
                Text("The menu bar icon has quick actions and Settings.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            OnboardingNotchIllustration()
                .frame(height: 90)

            VStack(spacing: 10) {
                Toggle("Launch at login", isOn: Binding(
                    get: { settings.launchAtLogin },
                    set: { settings.launchAtLogin = $0 }))
                Toggle(isOn: Binding(
                    get: { settings.openTrigger == .hover },
                    set: { settings.openTrigger = $0 ? .hover : .click })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Open on hover")
                        Text("Off means a click opens the notch.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .toggleStyle(.switch)
            .frame(maxWidth: 380)

            Button {
                close()
                Notch.open(tab: AppSettings.shared.lastTab)
            } label: {
                Text("Finish")
                    .frame(minWidth: 120)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct OnboardingNotchIllustration: View {
    @State private var pulse = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Capsule()
                .fill(Color.black)
                .frame(width: 220, height: 44)
                .shadow(color: .black.opacity(0.25), radius: 12, y: 6)

            Circle()
                .fill(Theme.accent)
                .frame(width: 8, height: 8)
                .scaleEffect(pulse ? 1.7 : 1)
                .opacity(pulse ? 0.35 : 1)
                .offset(x: 72)
        }
        .accessibilityHidden(true)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true)) {
                pulse = true
            }
        }
    }
}
