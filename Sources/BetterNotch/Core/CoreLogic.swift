import Foundation
import CoreGraphics

// Pure, framework-free logic used by the Core. Kept free of AppKit/SwiftUI so it can be
// self-checked with a plain `swift` script (see Tools/corelogic-selfcheck.sh).

/// How many notch tabs fit left of the camera housing, right of it, and in the overflow menu.
enum TabStripLayout {
    struct Split: Equatable { var left: Int; var right: Int; var overflow: Int }

    /// - Parameters:
    ///   - count: number of tabs.
    ///   - side: usable width on each side of the camera housing.
    ///   - pitch: width of one tab including spacing.
    ///   - rightReserved: width used on the right side by the fixed controls (window, pin, settings).
    ///   - overflowWidth: width of the "…" overflow button including spacing.
    static func split(count: Int, side: CGFloat, pitch: CGFloat, rightReserved: CGFloat, overflowWidth: CGFloat) -> Split {
        guard count > 0, pitch > 0 else { return Split(left: 0, right: 0, overflow: 0) }
        let leftCap = max(1, Int(((side + 2) / pitch).rounded(.down)))
        if count <= leftCap { return Split(left: count, right: 0, overflow: 0) }
        let rest = count - leftCap
        let rightAvail = max(0, side - rightReserved)
        let rightNoOverflow = max(0, Int(((rightAvail + 2) / pitch).rounded(.down)))
        if rest <= rightNoOverflow { return Split(left: leftCap, right: rest, overflow: 0) }
        let rightCap = max(0, Int(((rightAvail - overflowWidth + 2) / pitch).rounded(.down)))
        let right = min(rest, rightCap)
        return Split(left: leftCap, right: right, overflow: count - leftCap - right)
    }
}

/// Picks which live activity owns the collapsed strip.
enum LiveActivityRanking {
    struct Candidate { var id: String; var priority: Int; var expires: Date?; var seq: Int }

    /// Highest priority wins; on a tie the most recently *inserted* activity wins
    /// (updates to an existing activity keep their place, so the strip never flickers).
    static func winner(_ candidates: [Candidate], now: Date) -> String? {
        candidates
            .filter { $0.expires.map { $0 > now } ?? true }
            .max { ($0.priority, $0.seq) < ($1.priority, $1.seq) }?
            .id
    }

    /// Earliest future expiry, used to schedule the next purge instead of polling.
    static func nextExpiry(_ candidates: [Candidate], now: Date) -> Date? {
        candidates.compactMap(\.expires).filter { $0 > now }.min()
    }
}

/// Reorders only the visible subset of a full ordering, keeping hidden items in place.
enum TabOrdering {
    static func moveVisible(order: [String], isVisible: (String) -> Bool, from: IndexSet, to: Int) -> [String] {
        var visible = order.filter(isVisible)
        guard !visible.isEmpty, from.allSatisfy({ $0 < visible.count }), to >= 0, to <= visible.count else { return order }
        visible.move(fromOffsets: from, toOffset: to)
        var it = visible.makeIterator()
        return order.map { isVisible($0) ? (it.next() ?? $0) : $0 }
    }

    /// `head` ids (those present in `order`, deduplicated) first, then the rest of `order` unchanged.
    static func preferring(_ head: [String], in order: [String]) -> [String] {
        let known = Set(order)
        var seen = Set<String>()
        let h = head.filter { known.contains($0) && seen.insert($0).inserted }
        return h + order.filter { !seen.contains($0) }
    }

    /// Saved order first (unknown ids dropped, duplicates removed), then any new ids in default order.
    static func merge(saved: [String], all: [String]) -> [String] {
        let known = Set(all)
        var seen = Set<String>()
        let kept = saved.filter { known.contains($0) && seen.insert($0).inserted }
        return kept + all.filter { !seen.contains($0) }
    }
}

extension Array {
    /// Foundation-only stand-in for SwiftUI's `move(fromOffsets:toOffset:)`.
    fileprivate mutating func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        let moving = source.sorted().map { self[$0] }
        let before = source.filter { $0 < destination }.count
        for i in source.sorted(by: >) { remove(at: i) }
        insert(contentsOf: moving, at: destination - before)
    }
}

/// "#RRGGBB" / "RRGGBB" / "#RGB" parsing and formatting (sRGB 0...1 components).
enum HexColor {
    static func parse(_ hex: String) -> (r: Double, g: Double, b: Double)? {
        var s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s.removeFirst() }
        if s.count == 3 { s = s.map { "\($0)\($0)" }.joined() }
        guard s.count == 6, s.allSatisfy(\.isHexDigit), let v = UInt32(s, radix: 16) else { return nil }
        return (Double((v >> 16) & 0xff) / 255, Double((v >> 8) & 0xff) / 255, Double(v & 0xff) / 255)
    }

    static func format(r: Double, g: Double, b: Double) -> String {
        func c(_ x: Double) -> Int { Int((min(max(x.isFinite ? x : 0, 0), 1) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", c(r), c(g), c(b))
    }
}

/// Window-list geometry for "is an app fullscreen on this display".
enum FullscreenGeometry {
    /// `window` and `screen` are in CoreGraphics global coordinates (top-left origin).
    /// On notched displays fullscreen windows may start below the camera housing, so the top edge
    /// may sit anywhere within `topInset`.
    static func covers(window r: CGRect, screen s: CGRect, topInset: CGFloat) -> Bool {
        abs(r.minX - s.minX) < 1 && abs(r.width - s.width) < 1 && abs(r.maxY - s.maxY) < 1
            && r.minY >= s.minY - 1 && r.minY <= s.minY + topInset + 1
    }
}

/// Which UserDefaults keys belong in a settings export.
enum SettingsExportPolicy {
    private static let sensitive = ["apikey", "api_key", "token", "secret", "password", "credential", "cookie"]

    static func isSensitive(_ key: String) -> Bool {
        let k = key.lowercased()
        return sensitive.contains { k.contains($0) }
    }

    static func isExportable(_ key: String) -> Bool {
        (key.hasPrefix("core.") || key.hasPrefix("module.")) && !isSensitive(key)
    }
}
