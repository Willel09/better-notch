import SwiftUI

/// Procedural sky behind the forecast: gradient by condition and time of day,
/// sun on its daily arc or moon and stars, drifting clouds, rain, snow, fog and lightning.
struct WeatherSky: View {
    let condition: WeatherCondition
    let isDay: Bool
    let sunProgress: Double?
    let animate: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24, paused: !animate)) { ctx in
            let t = animate ? ctx.date.timeIntervalSinceReferenceDate : 0
            Canvas { gc, size in draw(&gc, size, t) }
        }
        .overlay(LinearGradient(colors: [.black.opacity(0.05), .black.opacity(0.35)], startPoint: .top, endPoint: .bottom))
        .allowsHitTesting(false)
    }

    // MARK: drawing

    private func draw(_ gc: inout GraphicsContext, _ size: CGSize, _ t: Double) {
        let rect = CGRect(origin: .zero, size: size)
        let (top, bottom) = condition.palette(isDay: isDay)
        let warm = isDay ? horizonWarmth : 0
        gc.fill(Path(rect), with: .linearGradient(
            Gradient(stops: [
                .init(color: top, location: 0),
                .init(color: bottom, location: 0.75),
                .init(color: Color(red: 1, green: 0.55, blue: 0.3).opacity(warm), location: 1),
            ]),
            startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))

        if isDay { drawSun(&gc, size) } else { drawNight(&gc, size, t) }

        switch condition {
        case .clear: break
        case .partlyCloudy: drawClouds(&gc, size, t, count: 3, alpha: isDay ? 0.55 : 0.25, low: false)
        case .overcast: drawClouds(&gc, size, t, count: 6, alpha: isDay ? 0.45 : 0.22, low: true)
        case .fog: drawFog(&gc, size, t)
        case .drizzle: drawClouds(&gc, size, t, count: 5, alpha: 0.35, low: true); drawRain(&gc, size, t, drops: 40, speed: 160)
        case .rain: drawClouds(&gc, size, t, count: 6, alpha: 0.35, low: true); drawRain(&gc, size, t, drops: 80, speed: 260)
        case .snow: drawClouds(&gc, size, t, count: 5, alpha: 0.35, low: true); drawSnow(&gc, size, t)
        case .storm:
            drawClouds(&gc, size, t, count: 7, alpha: 0.4, low: true)
            drawRain(&gc, size, t, drops: 90, speed: 300)
            drawLightning(&gc, size, t)
        }
    }

    /// Orange near sunrise and sunset.
    private var horizonWarmth: Double {
        guard let p = sunProgress else { return 0.25 }
        let edge = min(p, 1 - p)
        return edge < 0.12 ? 0.5 * (1 - edge / 0.12) : 0
    }

    private func drawSun(_ gc: inout GraphicsContext, _ size: CGSize) {
        let p = sunProgress ?? 0.5
        let x = size.width * (0.08 + 0.84 * p)
        let y = size.height * (0.95 - 0.8 * sin(.pi * p))
        let dim = condition == .clear ? 1.0 : condition == .partlyCloudy ? 0.75 : 0.35
        let glow = max(size.width, size.height) * 0.45
        gc.fill(Path(ellipseIn: CGRect(x: x - glow, y: y - glow, width: glow * 2, height: glow * 2)),
                with: .radialGradient(Gradient(colors: [Color(red: 1, green: 0.92, blue: 0.7).opacity(0.45 * dim), .clear]),
                                      center: CGPoint(x: x, y: y), startRadius: 0, endRadius: glow))
        let r: CGFloat = 16
        gc.fill(Path(ellipseIn: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)),
                with: .color(Color(red: 1, green: 0.95, blue: 0.8).opacity(0.85 * dim)))
    }

    private func drawNight(_ gc: inout GraphicsContext, _ size: CGSize, _ t: Double) {
        let visible = condition == .clear || condition == .partlyCloudy
        if visible {
            var rng = WeatherSkyRandom(seed: 7)
            for i in 0..<60 {
                let x = rng.next() * size.width
                let y = rng.next() * size.height * 0.8
                let twinkle = 0.5 + 0.5 * sin(t * (0.8 + rng.next() * 1.5) + Double(i))
                let s = 0.7 + rng.next() * 1.3
                gc.fill(Path(ellipseIn: CGRect(x: x, y: y, width: s, height: s)), with: .color(.white.opacity(0.25 + 0.55 * twinkle)))
            }
        }
        let c = CGPoint(x: size.width * 0.82, y: size.height * 0.28)
        let r: CGFloat = 13
        gc.fill(Path(ellipseIn: CGRect(x: c.x - 60, y: c.y - 60, width: 120, height: 120)),
                with: .radialGradient(Gradient(colors: [.white.opacity(visible ? 0.16 : 0.06), .clear]), center: c, startRadius: 0, endRadius: 60))
        var moon = Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
        moon = moon.subtracting(Path(ellipseIn: CGRect(x: c.x - r + 7, y: c.y - r - 3, width: r * 2, height: r * 2)))
        gc.fill(moon, with: .color(Color(red: 0.95, green: 0.95, blue: 0.88).opacity(visible ? 0.9 : 0.35)))
    }

    private func drawClouds(_ gc: inout GraphicsContext, _ size: CGSize, _ t: Double, count: Int, alpha: Double, low: Bool) {
        var rng = WeatherSkyRandom(seed: 42)
        var layer = gc
        layer.addFilter(.blur(radius: 10))
        for _ in 0..<count {
            let w = size.width * (0.25 + rng.next() * 0.3)
            let h = w * (0.28 + rng.next() * 0.12)
            let speed = 4 + rng.next() * 8
            let span = size.width + w * 2
            let x = (rng.next() * span + t * speed).truncatingRemainder(dividingBy: span) - w
            let y = size.height * (low ? 0.05 + rng.next() * 0.55 : 0.05 + rng.next() * 0.35)
            let shade = isDay ? 1.0 : 0.6
            var blob = Path(ellipseIn: CGRect(x: x, y: y, width: w, height: h))
            blob.addEllipse(in: CGRect(x: x + w * 0.2, y: y - h * 0.35, width: w * 0.5, height: h * 0.9))
            blob.addEllipse(in: CGRect(x: x + w * 0.5, y: y - h * 0.2, width: w * 0.4, height: h * 0.8))
            layer.fill(blob, with: .color(Color(white: shade).opacity(alpha)))
        }
    }

    private func drawFog(_ gc: inout GraphicsContext, _ size: CGSize, _ t: Double) {
        var layer = gc
        layer.addFilter(.blur(radius: 8))
        for i in 0..<5 {
            let y = size.height * (0.2 + Double(i) * 0.17)
            let dx = sin(t * 0.15 + Double(i)) * 30
            layer.fill(Path(CGRect(x: -40 + dx, y: y, width: size.width + 80, height: 14)), with: .color(.white.opacity(0.14)))
        }
    }

    private func drawRain(_ gc: inout GraphicsContext, _ size: CGSize, _ t: Double, drops: Int, speed: Double) {
        var rng = WeatherSkyRandom(seed: 99)
        var path = Path()
        for _ in 0..<drops {
            let x0 = rng.next() * (size.width + 40)
            let phase = rng.next() * (size.height + 20)
            let v = speed * (0.8 + rng.next() * 0.4)
            let y = (phase + t * v).truncatingRemainder(dividingBy: size.height + 20) - 10
            let x = x0 - y * 0.15
            path.move(to: CGPoint(x: x, y: y))
            path.addLine(to: CGPoint(x: x - 1.5, y: y + 9))
        }
        gc.stroke(path, with: .color(Color(red: 0.75, green: 0.85, blue: 1).opacity(0.45)), lineWidth: 1)
    }

    private func drawSnow(_ gc: inout GraphicsContext, _ size: CGSize, _ t: Double) {
        var rng = WeatherSkyRandom(seed: 5)
        for _ in 0..<70 {
            let x0 = rng.next() * size.width
            let phase = rng.next() * size.height
            let v = 18 + rng.next() * 20
            let r = 1 + rng.next() * 1.8
            let y = (phase + t * v).truncatingRemainder(dividingBy: size.height + 6) - 3
            let x = x0 + sin(t * 0.8 + phase) * 6
            gc.fill(Path(ellipseIn: CGRect(x: x, y: y, width: r * 2, height: r * 2)), with: .color(.white.opacity(0.75)))
        }
    }

    private func drawLightning(_ gc: inout GraphicsContext, _ size: CGSize, _ t: Double) {
        // A short flash roughly every seven seconds.
        let cycle = t.truncatingRemainder(dividingBy: 7)
        guard cycle < 0.18 else { return }
        let strength = cycle < 0.06 || (cycle > 0.11 && cycle < 0.15) ? 0.35 : 0.1
        gc.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.white.opacity(strength)))
    }
}

/// Deterministic generator so stars and clouds stay put between frames.
private struct WeatherSkyRandom {
    private var state: UInt64
    init(seed: UInt64) { state = seed &* 0x9E3779B97F4A7C15 | 1 }
    mutating func next() -> Double {
        state ^= state << 13; state ^= state >> 7; state ^= state << 17
        return Double(state % 10_000) / 10_000
    }
}
