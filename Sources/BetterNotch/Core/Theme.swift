import SwiftUI

/// Better Notch look: true-black island, soft graphite cards, one accent color.
enum Theme {
    static var accent: Color { Color(nsColor: accentNSColor) }
    static var accentNSColor: NSColor { NSColor(hex: UserDefaults.standard.string(forKey: "core.accentHex") ?? "#0A84FF") ?? .systemBlue }
    /// Text/icon color that stays readable on top of `accent` fills.
    static var onAccent: Color {
        guard let c = accentNSColor.usingColorSpace(.sRGB) else { return .black }
        let luma = 0.2126 * c.redComponent + 0.7152 * c.greenComponent + 0.0722 * c.blueComponent
        return luma > 0.5 ? .black : .white
    }
    static let card = Color.white.opacity(0.07)
    static let cardHover = Color.white.opacity(0.12)
    static let stroke = Color.white.opacity(0.08)
    static let secondary = Color.white.opacity(0.62)
    static let tertiary = Color.white.opacity(0.50)
    static let radius: CGFloat = 14

    // Semantic palette (dark notch). Use these instead of ad-hoc colors.
    static let blue = Color(red: 0.04, green: 0.52, blue: 1.0)      // selection, today, times, links
    static let green = Color(red: 0.19, green: 0.82, blue: 0.35)    // battery, health, running, success
    static let orange = Color(red: 1.0, green: 0.62, blue: 0.04)    // focus/work labels, warnings, waveform
    static let yellow = Color(red: 1.0, green: 0.84, blue: 0.04)    // sun, waiting
    static let red = Color(red: 1.0, green: 0.27, blue: 0.23)       // live, errors, recording
    static let purple = Color(red: 0.75, green: 0.35, blue: 0.95)
    /// Row/list item fill (one step quieter than a card).
    static let row = Color.white.opacity(0.05)
    static let rowHover = Color.white.opacity(0.09)
    /// Hairline divider between flat widgets.
    static let divider = Color.white.opacity(0.10)
    static let rowRadius: CGFloat = 10
}

/// Top row of every notch tab: title, optional context chip, trailing circular buttons.
/// e.g. `NotchHeader("Calendar", subtitle: "December 2026") { NotchChip("Today") } trailing: { NotchIconButton(...) }`
struct NotchHeader<Chip: View, Trailing: View>: View {
    let title: String
    var subtitle: String? = nil
    @ViewBuilder var chip: Chip
    @ViewBuilder var trailing: Trailing
    init(_ title: String, subtitle: String? = nil, @ViewBuilder chip: () -> Chip = { EmptyView() }, @ViewBuilder trailing: () -> Trailing = { EmptyView() }) {
        self.title = title; self.subtitle = subtitle; self.chip = chip(); self.trailing = trailing()
    }
    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Text(title).font(.system(size: 14, weight: .bold)).foregroundStyle(.white).lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            if let subtitle {
                Text(subtitle).font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.secondary).lineLimit(1)
            }
            chip
            Spacer(minLength: 8)
            HStack(spacing: 6) { trailing }
        }
        .frame(height: 24)
    }
}

/// Small dark pill: icon + text (+ optional chevron). Used for profile/source/filter context.
struct NotchChip: View {
    let text: String
    var symbol: String? = nil
    var tint: Color = .white
    var chevron = false
    var selected = false
    var action: (() -> Void)? = nil
    var help: String? = nil
    @State private var hover = false
    init(_ text: String, symbol: String? = nil, tint: Color = .white, chevron: Bool = false, selected: Bool = false,
         help: String? = nil, action: (() -> Void)? = nil) {
        self.text = text; self.symbol = symbol; self.tint = tint; self.chevron = chevron; self.selected = selected; self.help = help; self.action = action
    }
    var body: some View {
        let label = HStack(spacing: 4) {
            if let symbol { Image(systemName: symbol).font(.system(size: 9, weight: .bold)).foregroundStyle(selected ? .black : tint) }
            Text(text).font(.system(size: 10, weight: .semibold)).lineLimit(1)
            if chevron { Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold)).foregroundStyle(selected ? .black.opacity(0.6) : Theme.secondary) }
        }
        .foregroundStyle(selected ? .black : .white)
        .padding(.horizontal, 8).frame(height: 20)
        .background(Capsule().fill(selected ? Color.white : (hover ? Theme.cardHover : Theme.card)))
        .contentShape(Capsule())
        if let action {
            Button(action: action) { label }.buttonStyle(.plain).onHover { hover = $0 }.accessibilityLabel(text)
                .notchHelp(help ?? text)
        } else { label }
    }
}

/// White filled pill with black text ("Select", "Focus", "Join").
struct NotchPillButton: View {
    let title: String
    var symbol: String? = nil
    var prominent = true
    /// Tooltip (defaults to the title).
    var help: String? = nil
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let symbol { Image(systemName: symbol).font(.system(size: 9, weight: .bold)) }
                Text(title).font(.system(size: 10, weight: .semibold)).lineLimit(1)
            }
            .foregroundStyle(prominent ? .black : .white)
            .padding(.horizontal, 10).frame(height: 22)
            .background(Capsule().fill(prominent ? Color.white.opacity(hover ? 0.85 : 1) : (hover ? Theme.cardHover : Theme.card)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain).onHover { hover = $0 }
        .notchHelp(help ?? title)
    }
}

/// Dashed rounded container (drop zones, device grids).
struct NotchDashedContainer<Content: View>: View {
    var highlighted = false
    @ViewBuilder var content: Content
    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(highlighted ? Theme.blue.opacity(0.10) : .clear))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(highlighted ? Theme.blue : Color.white.opacity(0.22), style: StrokeStyle(lineWidth: 1, dash: [4, 4])))
    }
}

/// Quiet list row with hover highlight.
struct NotchRow<Content: View>: View {
    var selected = false
    @ViewBuilder var content: Content
    @State private var hover = false
    var body: some View {
        content
            .padding(.horizontal, 10).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: Theme.rowRadius, style: .continuous)
                .fill(selected ? Theme.cardHover : (hover ? Theme.rowHover : Theme.row)))
            .contentShape(RoundedRectangle(cornerRadius: Theme.rowRadius, style: .continuous))
            .onHover { hover = $0 }
    }
}

/// Green/orange/red battery pill like "▮ 85%".
struct NotchBatteryPill: View {
    let percent: Int
    var charging = false
    var body: some View {
        let tint = percent <= 15 ? Theme.red : percent <= 30 ? Theme.orange : Theme.green
        HStack(spacing: 3) {
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.2)).frame(width: 14, height: 6)
                Capsule().fill(tint).frame(width: max(2, 14 * CGFloat(min(max(percent, 0), 100)) / 100), height: 6)
            }
            if charging { Image(systemName: "bolt.fill").font(.system(size: 7)).foregroundStyle(tint) }
            Text("\(percent)%").font(.system(size: 9, weight: .semibold)).monospacedDigit()
        }
        .padding(.horizontal, 5).frame(height: 14)
        .background(Capsule().fill(Color.white.opacity(0.08)))
        .accessibilityElement().accessibilityLabel("Battery \(percent) percent\(charging ? ", charging" : "")")
    }
}

/// Thin vertical divider between flat dashboard widgets.
struct NotchVDivider: View {
    var body: some View { Rectangle().fill(Theme.divider).frame(width: 1).padding(.vertical, 6) }
}

/// Standard card used across modules inside the notch.
struct NotchCard<Content: View>: View {
    var padding: CGFloat = 10
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).fill(Theme.card))
            .overlay(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).stroke(Theme.stroke, lineWidth: 0.5))
    }
}

/// Small circular icon button used in notch UIs.
struct NotchIconButton: View {
    let symbol: String
    var size: CGFloat = 26
    /// Tooltip + accessibility label (defaults to a label derived from the symbol name).
    var help: String = ""
    var tint: Color = .white
    /// Where the tooltip appears.
    var helpEdge: Edge = .bottom
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size * 0.46, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: size, height: size)
                .background(Circle().fill(hover ? Theme.cardHover : Theme.card))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        // Icon-only: VoiceOver reads the help text (falls back to the symbol name).
        .accessibilityLabel(Text(label))
        .notchHelp(label, edge: helpEdge)
    }

    private var label: String { help.isEmpty ? Self.fallbackLabel(symbol) : help }

    static func fallbackLabel(_ symbol: String) -> String {
        symbol.replacingOccurrences(of: ".fill", with: "").replacingOccurrences(of: ".", with: " ")
    }
}

/// Section header text in notch UIs.
struct NotchLabel: View {
    let text: String
    var body: some View {
        Text(text).font(.system(size: 9, weight: .bold)).tracking(0.6).foregroundStyle(Theme.tertiary).textCase(.uppercase)
            .accessibilityAddTraits(.isHeader)
    }
}

/// A thin progress bar.
struct NotchBar: View {
    var value: Double // 0...1
    var tint: Color = Theme.accent
    var height: CGFloat = 4
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.12))
                Capsule().fill(tint).frame(width: max(height, g.size.width * min(max(value, 0), 1)))
            }
        }
        .frame(height: height)
        .accessibilityElement()
        .accessibilityLabel("Progress")
        .accessibilityValue("\(Int((min(max(value.isFinite ? value : 0, 0), 1) * 100).rounded())) percent")
    }
}

/// Placeholder shown when a module needs a permission.
struct PermissionNeededView: View {
    let kind: PermissionKind
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "lock.shield").font(.system(size: 22)).foregroundStyle(Theme.accent)
            Text("\(Permissions.title(kind)) access needed").font(.system(size: 12, weight: .semibold))
            Text(Permissions.explanation(kind)).font(.system(size: 11)).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
            Button("Grant access") { Permissions.request(kind) }.buttonStyle(.borderedProminent).controlSize(.small)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
    }
}

/// Tooltip that works inside the non-activating notch panel (SwiftUI `.help` often never shows there).
/// Small dark rounded label, 11pt white, after 0.5s hover; drawn as an overlay (no layout shift).
struct NotchHelpModifier: ViewModifier {
    let text: String
    var edge: Edge = .bottom
    @State private var show = false
    @State private var task: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .help(text)
            .accessibilityHint(Text(text))
            .onHover { h in
                task?.cancel()
                if h, !text.isEmpty {
                    task = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 500_000_000)
                        if !Task.isCancelled { show = true }
                    }
                } else {
                    show = false
                }
            }
            .onDisappear { task?.cancel(); show = false }
            .overlay(alignment: overlayAlignment) {
                if show { positioned.allowsHitTesting(false).transition(.opacity) }
            }
            .zIndex(show ? 10 : 0)
            .animation(.easeOut(duration: 0.12), value: show)
    }

    private var overlayAlignment: Alignment {
        switch edge {
        case .top: return .top
        case .bottom: return .bottom
        case .leading: return .leading
        case .trailing: return .trailing
        }
    }

    private var label: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.white)
            .lineLimit(1)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color(white: 0.12)))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.4), radius: 4, y: 2)
            .fixedSize()
            .environment(\.colorScheme, .dark)
    }

    @ViewBuilder private var positioned: some View {
        switch edge {
        case .bottom: label.alignmentGuide(.bottom) { d in d[.top] - 5 }
        case .top: label.alignmentGuide(.top) { d in d.height + 5 }
        case .leading: label.alignmentGuide(.leading) { d in d.width + 6 }
        case .trailing: label.alignmentGuide(.trailing) { _ in -6 }
        }
    }
}

extension View {
    /// In-panel tooltip (also sets `.help` and an accessibility hint). `edge` = where the label appears.
    func notchHelp(_ text: String, edge: Edge = .bottom) -> some View {
        modifier(NotchHelpModifier(text: text, edge: edge))
    }

    /// Fixes a view's color scheme for the always-dark notch.
    func notchStyle() -> some View { self.foregroundStyle(.white).environment(\.colorScheme, .dark) }
}
