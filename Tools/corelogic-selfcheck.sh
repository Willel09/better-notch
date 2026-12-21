#!/bin/zsh
# Self-checks for Sources/BetterNotch/Core/CoreLogic.swift (pure logic, no app launch).
#   ./Tools/corelogic-selfcheck.sh
set -euo pipefail
cd "$(dirname "$0")/.."
TMP=$(mktemp -d "${TMPDIR:-/tmp}/bn-selfcheck.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
cp Sources/BetterNotch/Core/CoreLogic.swift "$TMP/CoreLogic.swift"
cat > "$TMP/main.swift" <<'EOF'
import Foundation
import CoreGraphics

// TabStripLayout
let side: CGFloat = (660 - 185 - 8) / 2 - 12   // 221.5
var s = TabStripLayout.split(count: 3, side: side, pitch: 28, rightReserved: 78, overflowWidth: 30)
assert(s == .init(left: 3, right: 0, overflow: 0))
s = TabStripLayout.split(count: 35, side: side, pitch: 28, rightReserved: 78, overflowWidth: 30)
assert(s.left == 7 && s.left + s.right + s.overflow == 35 && s.overflow > 0)
assert(CGFloat(s.right) * 28 + 30 + 78 <= side + 2, "right side must not overflow")
s = TabStripLayout.split(count: 10, side: side, pitch: 28, rightReserved: 78, overflowWidth: 30)
assert(s == .init(left: 7, right: 3, overflow: 0))
s = TabStripLayout.split(count: 0, side: side, pitch: 28, rightReserved: 78, overflowWidth: 30)
assert(s == .init(left: 0, right: 0, overflow: 0))
s = TabStripLayout.split(count: 5, side: 10, pitch: 28, rightReserved: 78, overflowWidth: 30)
assert(s.left == 1 && s.right == 0 && s.overflow == 4)

// LiveActivityRanking
let now = Date()
typealias C = LiveActivityRanking.Candidate
assert(LiveActivityRanking.winner([], now: now) == nil)
assert(LiveActivityRanking.winner([C(id: "a", priority: 0, expires: nil, seq: 1), C(id: "b", priority: 5, expires: nil, seq: 0)], now: now) == "b")
assert(LiveActivityRanking.winner([C(id: "a", priority: 0, expires: nil, seq: 1), C(id: "b", priority: 0, expires: nil, seq: 2)], now: now) == "b")
assert(LiveActivityRanking.winner([C(id: "a", priority: 0, expires: nil, seq: 1), C(id: "h", priority: 100, expires: now.addingTimeInterval(-1), seq: 9)], now: now) == "a")
assert(LiveActivityRanking.nextExpiry([C(id: "a", priority: 0, expires: now.addingTimeInterval(5), seq: 1), C(id: "b", priority: 0, expires: now.addingTimeInterval(2), seq: 2)], now: now) == now.addingTimeInterval(2))

// TabOrdering
let order = ["a", "B", "c", "D", "e"]
let vis: (String) -> Bool = { $0 == $0.lowercased() }
assert(TabOrdering.moveVisible(order: order, isVisible: vis, from: [2], to: 0) == ["e", "B", "a", "D", "c"])
assert(TabOrdering.moveVisible(order: order, isVisible: vis, from: [0], to: 3) == ["c", "B", "e", "D", "a"])
assert(TabOrdering.moveVisible(order: order, isVisible: vis, from: [7], to: 0) == order)
assert(TabOrdering.merge(saved: ["c", "x", "a", "c"], all: ["a", "b", "c"]) == ["c", "a", "b"])

// HexColor
assert(HexColor.parse("#5BE3B0").map { HexColor.format(r: $0.r, g: $0.g, b: $0.b) } == "#5BE3B0")
assert(HexColor.parse("fff").map { HexColor.format(r: $0.r, g: $0.g, b: $0.b) } == "#FFFFFF")
assert(HexColor.parse("#12345") == nil && HexColor.parse("#GGGGGG") == nil && HexColor.parse("") == nil)
assert(HexColor.format(r: 1.2, g: -1, b: 0.5) == "#FF0080")
assert(HexColor.format(r: .nan, g: 0, b: 0) == "#000000")

// FullscreenGeometry
let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
assert(FullscreenGeometry.covers(window: screen, screen: screen, topInset: 32))
assert(FullscreenGeometry.covers(window: CGRect(x: 0, y: 32, width: 1512, height: 950), screen: screen, topInset: 32))
assert(!FullscreenGeometry.covers(window: CGRect(x: 0, y: 25, width: 1512, height: 957), screen: screen, topInset: 0))
assert(!FullscreenGeometry.covers(window: CGRect(x: 0, y: 0, width: 1000, height: 982), screen: screen, topInset: 32))

// SettingsExportPolicy
assert(SettingsExportPolicy.isExportable("core.accentHex"))
assert(SettingsExportPolicy.isExportable("module.media.showLyrics"))
assert(!SettingsExportPolicy.isExportable("module.translate.apiKey"))
assert(!SettingsExportPolicy.isExportable("module.codehosting.githubToken"))
assert(!SettingsExportPolicy.isExportable("NSWindow Frame BetterNotchSettings"))

print("corelogic self-check: OK")
EOF
swiftc -Onone -o "$TMP/check" "$TMP/CoreLogic.swift" "$TMP/main.swift"
"$TMP/check"
