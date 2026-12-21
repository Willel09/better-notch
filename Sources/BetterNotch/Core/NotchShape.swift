import SwiftUI

/// Island outline: flares outward at the top (melts into the bezel like the hardware notch),
/// continuous (squircle-like) corners at the bottom.
struct NotchShape: Shape {
    var topRadius: CGFloat
    var bottomRadius: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { .init(topRadius, bottomRadius) }
        set { topRadius = newValue.first; bottomRadius = newValue.second }
    }

    func path(in rect: CGRect) -> Path {
        var p = Path()
        let t = max(0, min(topRadius, rect.width / 4))
        let b = max(0, min(bottomRadius, (rect.width - 2 * t) / 2.6, (rect.height - t) / 1.3))
        // A continuous corner starts a little earlier than a circular one and eases in.
        let e = b * 1.28, k = b * 0.30
        let l = rect.minX + t, r = rect.maxX - t
        p.move(to: CGPoint(x: rect.minX, y: rect.minY))
        p.addQuadCurve(to: CGPoint(x: l, y: rect.minY + t), control: CGPoint(x: l, y: rect.minY))
        p.addLine(to: CGPoint(x: l, y: rect.maxY - e))
        p.addCurve(to: CGPoint(x: l + e, y: rect.maxY), control1: CGPoint(x: l, y: rect.maxY - k), control2: CGPoint(x: l + k, y: rect.maxY))
        p.addLine(to: CGPoint(x: r - e, y: rect.maxY))
        p.addCurve(to: CGPoint(x: r, y: rect.maxY - e), control1: CGPoint(x: r - k, y: rect.maxY), control2: CGPoint(x: r, y: rect.maxY - k))
        p.addLine(to: CGPoint(x: r, y: rect.minY + t))
        p.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY), control: CGPoint(x: r, y: rect.minY))
        p.closeSubpath()
        return p
    }
}
