import SwiftUI

/// Better Notch look: true-black island, soft graphite cards, one accent color.
enum Theme {
    static var accent: Color { Color(nsColor: accentNSColor) }
    static var accentNSColor: NSColor { NSColor(hex: UserDefaults.standard.string(forKey: "core.accentHex") ?? "#5BE3B0") ?? .systemTeal }
    static let card = Color.white.opacity(0.07)
    static let cardHover = Color.white.opacity(0.12)
    static let stroke = Color.white.opacity(0.08)
    static let secondary = Color.white.opacity(0.55)
    static let tertiary = Color.white.opacity(0.35)
    static let radius: CGFloat = 14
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
    var help: String = ""
    var tint: Color = .white
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size * 0.46, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: size, height: size)
                .background(Circle().fill(hover ? Theme.cardHover : Theme.card))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(help)
    }
}

/// Section header text in notch UIs.
struct NotchLabel: View {
    let text: String
    var body: some View {
        Text(text).font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.tertiary).textCase(.uppercase)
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
    }
}

extension View {
    /// Fixes a view's color scheme for the always-dark notch.
    func notchStyle() -> some View { self.foregroundStyle(.white).environment(\.colorScheme, .dark) }
}
