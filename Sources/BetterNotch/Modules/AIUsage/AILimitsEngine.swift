import Foundation
import SwiftUI

// MARK: - Models

/// One rate-limit window ready for display.
struct AILimitWindow: Equatable {
    var label: String
    var percent: Double          // 0...100+ (used)
    var resetsAt: Date?
    var stale = false            // data older than the window / window already reset
    var observedAt: Date?
    var detail: String? = nil
    var cacheDetail: String? = nil
    var learning = false         // Auto plan: not enough history yet
}

struct AICodexLimitReading: Equatable {
    var windows: [AILimitWindow]
    var plan: String?
}

struct AIClaudeUsageReading: Equatable {
    var blockTokens = 0          // input + output
    var blockCacheTokens = 0     // cache creation (not counted in %)
    var completedBlocks = 0
    var completedTotals: [Int] = []   // input+output per completed 5h block
    var peakBlockTokens = 0      // highest completed 5h block (input + output)
    var weekCacheTokens = 0
    var blockStart: Date?
    var blockEnd: Date?
    var burnPerMinute: Double = 0
    var weekTokens = 0
    var hasData = false
}

/// Real Claude usage that Claude Code itself caches in ~/.claude.json (`cachedUsageUtilization`).
struct AIClaudeLiveReading: Equatable {
    var windows: [AILimitWindow]
    var fetchedAt: Date?
}

struct AILimitsSnapshot: Equatable {
    var codex: AICodexLimitReading?
    var claude: AIClaudeUsageReading?
    var claudeLive: AIClaudeLiveReading?
}

struct AIDetectedPlan: Equatable {
    var provider: AIUsageProvider
    var plan: String
}

enum AIClaudePlan: String, CaseIterable, Identifiable {
    case auto, pro, max5, max20, custom
    var id: String { rawValue }
    var title: String {
        switch self {
        case .auto: return "Auto"
        case .pro: return "Pro"
        case .max5: return "Max 5x"
        case .max20: return "Max 20x"
        case .custom: return "Custom"
        }
    }
    /// Community-derived approximations (input + output tokens per 5h block).
    /// Anthropic does not publish token limits, so these are rough.
    var blockTokens: Int {
        switch self {
        case .pro: return 19_000
        case .max5: return 88_000
        case .max20: return 220_000
        case .auto, .custom: return 0
        }
    }
    /// Rough weekly allowance as a multiple of the 5h block.
    var weeklyTokens: Int { blockTokens * 14 }
}

enum AILimitStyle {
    static func color(_ percent: Double) -> Color {
        percent >= 85 ? Theme.red : (percent >= 60 ? Theme.yellow : Theme.green)
    }

    static func countdown(to date: Date?, now: Date = Date()) -> String {
        guard let date else { return "" }
        let s = Int(date.timeIntervalSince(now))
        if s <= 0 { return "resetting" }
        let d = s / 86_400, h = (s % 86_400) / 3600, m = (s % 3600) / 60
        if d > 0 { return "resets in \(d)d \(h)h" }
        if h > 0 { return "resets in \(h)h \(m)m" }
        return "resets in \(max(1, m))m"
    }
}

// MARK: - Engine

/// Reads local logs only. All file IO happens on a private serial queue.
final class AILimitsEngine: @unchecked Sendable {
    struct Config: Sendable {
        var codexHomes: [String]
        var codex: Bool
        var claude: Bool
    }

    private let queue = DispatchQueue(label: "bn.aiagents.limits", qos: .utility)
    private struct ClaudeEntry { let date: Date; let tokens: Int; let cache: Int; let key: String }
    private struct ClaudeFileCache { let mtime: Date; let size: Int; let entries: [ClaudeEntry] }
    private var claudeCache: [String: ClaudeFileCache] = [:]

    func reset() { queue.async { self.claudeCache = [:] } }

    func scan(_ config: Config, completion: @escaping @Sendable (AILimitsSnapshot) -> Void) {
        queue.async {
            var snap = AILimitsSnapshot()
            let now = Date()
            if config.codex { snap.codex = self.scanCodex(homes: config.codexHomes, now: now) }
            if config.claude {
                snap.claude = self.scanClaude(now: now)
                snap.claudeLive = Self.readClaudeLive(now: now)
            }
            completion(snap)
        }
    }

    // MARK: Codex

    private func scanCodex(homes extra: [String], now: Date) -> AICodexLimitReading? {
        let home = NSHomeDirectory()
        let roots = AICodexHome.discover(home: home, additionalHomes: extra).map(\.sessionsPath)
        let fm = FileManager.default
        var files: [(URL, Date)] = []
        for root in roots {
            guard let en = fm.enumerator(at: URL(fileURLWithPath: root),
                                         includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
                                         options: [.skipsHiddenFiles]) else { continue }
            for case let url as URL in en {
                guard url.lastPathComponent.hasPrefix("rollout-"), url.pathExtension == "jsonl",
                      let v = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                      v.isRegularFile == true, let m = v.contentModificationDate,
                      now.timeIntervalSince(m) < 8 * 86_400 else { continue }
                files.append((url, m))
            }
        }
        files.sort { $0.1 > $1.1 }
        var best: (Date, [String: Any])?
        for (url, _) in files.prefix(8) {
            if let found = Self.lastRateLimits(in: url), best == nil || found.0 > best!.0 { best = found }
            if best != nil { break } // newest file that has any event wins
        }
        guard let (observed, limits) = best else { return nil }
        var windows: [AILimitWindow] = []
        for key in ["primary", "secondary"] {
            guard let raw = limits[key] as? [String: Any],
                  let pct = AIAgentLogNumber.number(raw["used_percent"])?.doubleValue, pct >= 0 else { continue }
            let minutes = AIAgentLogNumber.count(raw["window_minutes"])
            var resets: Date?
            if let at = AIAgentLogNumber.number(raw["resets_at"])?.doubleValue, at > 0 {
                resets = Date(timeIntervalSince1970: at)
            } else if let inSec = AIAgentLogNumber.number(raw["resets_in_seconds"])?.doubleValue, inSec >= 0 {
                resets = observed.addingTimeInterval(inSec)
            }
            let label = Self.windowLabel(minutes: minutes, fallback: key == "primary" ? "5h" : "Weekly")
            var stale = false
            if let resets, resets <= now { stale = true }
            else if minutes > 0, now.timeIntervalSince(observed) > Double(minutes) * 60 { stale = true }
            windows.append(AILimitWindow(label: label, percent: pct, resetsAt: resets, stale: stale, observedAt: observed))
        }
        guard !windows.isEmpty else { return nil }
        let plan = (limits["plan_type"] as? String).flatMap { $0.isEmpty ? nil : $0.capitalized }
        return AICodexLimitReading(windows: windows, plan: plan)
    }

    private static func windowLabel(minutes: Int, fallback: String) -> String {
        guard minutes > 0 else { return fallback }
        if minutes >= 10_000 { return "Weekly" }
        if minutes % 1440 == 0 { return "\(minutes / 1440)d" }
        if minutes % 60 == 0 { return "\(minutes / 60)h" }
        return "\(minutes)m"
    }

    private static let isoFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()
    private static let iso: ISO8601DateFormatter = ISO8601DateFormatter()
    private static func date(_ s: String?) -> Date? {
        guard let s else { return nil }
        return isoFrac.date(from: s) ?? iso.date(from: s)
    }

    /// Reads backwards in 256 KB chunks (max 4 MB) for the last token_count event that has rate_limits.
    private static func lastRateLimits(in url: URL) -> (Date, [String: Any])? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let end = try? handle.seekToEnd(), end > 0 else { return nil }
        let chunk: UInt64 = 256 * 1024
        var offset = end
        var carry = Data()
        let needle = Data("\"rate_limits\"".utf8)
        var read: UInt64 = 0
        while offset > 0, read < 4 * 1024 * 1024 {
            let size = min(chunk, offset)
            offset -= size; read += size
            try? handle.seek(toOffset: offset)
            guard var data = try? handle.read(upToCount: Int(size)) else { return nil }
            data.append(carry)
            let result: (Date, [String: Any])? = autoreleasepool {
                var lines = data.split(separator: 0x0A, omittingEmptySubsequences: true).map { Data($0) }
                if offset > 0, !lines.isEmpty { carry = lines.removeFirst() } else { carry = Data() }
                for line in lines.reversed() where line.range(of: needle) != nil {
                    guard let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                          o["type"] as? String == "event_msg",
                          let p = o["payload"] as? [String: Any], p["type"] as? String == "token_count",
                          let rl = p["rate_limits"] as? [String: Any],
                          rl["primary"] is [String: Any] || rl["secondary"] is [String: Any] else { continue }
                    return (date(o["timestamp"] as? String) ?? Date(), rl)
                }
                return nil
            }
            if let result { return result }
        }
        return nil
    }

    // MARK: Claude live (cached by Claude Code; no token, no network)

    private static func readClaudeLive(now: Date) -> AIClaudeLiveReading? {
        let url = URL(fileURLWithPath: NSHomeDirectory() + "/.claude.json")
        guard let data = try? Data(contentsOf: url),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let cache = root["cachedUsageUtilization"] as? [String: Any],
              let util = cache["utilization"] as? [String: Any] else { return nil }
        let fetched = AIAgentLogNumber.number(cache["fetchedAtMs"]).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
        let tooOld = fetched.map { now.timeIntervalSince($0) > 6 * 3600 } ?? true
        var windows: [AILimitWindow] = []
        for (key, label) in [("five_hour", "5h"), ("seven_day", "Weekly"), ("seven_day_opus", "Opus"), ("seven_day_sonnet", "Sonnet")] {
            guard let w = util[key] as? [String: Any],
                  let pct = (AIAgentLogNumber.number(w["utilization_precise"]) ?? AIAgentLogNumber.number(w["utilization"]))?.doubleValue
            else { continue }
            let resets = date(w["resets_at"] as? String)
            let stale = tooOld || (resets.map { $0 <= now } ?? false)
            windows.append(AILimitWindow(label: label, percent: pct, resetsAt: resets, stale: stale, observedAt: fetched))
        }
        return windows.isEmpty ? nil : AIClaudeLiveReading(windows: windows, fetchedAt: fetched)
    }

    /// Plan detection. Reads only plan fields: oauthAccount.{organizationType, *RateLimitTier, seatTier}
    /// from ~/.claude.json and the `chatgpt_plan_type` claim of the Codex id_token. Nothing is stored or logged.
    static func detectPlans(codexHomes extra: [String]) -> [AIDetectedPlan] {
        var out: [AIDetectedPlan] = []
        if let data = try? Data(contentsOf: URL(fileURLWithPath: NSHomeDirectory() + "/.claude.json")),
           let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let acct = root["oauthAccount"] as? [String: Any] {
            let parts = ["organizationType", "userRateLimitTier", "organizationRateLimitTier", "seatTier"]
                .compactMap { acct[$0] as? String }.joined(separator: " ").lowercased()
            let plan: String?
            if parts.contains("max") { plan = parts.contains("20x") ? "Max 20x" : (parts.contains("5x") ? "Max 5x" : "Max") }
            else if parts.contains("enterprise") { plan = "Enterprise" }
            else if parts.contains("team") { plan = "Team" }
            else if parts.contains("pro") { plan = "Pro" }
            else if parts.contains("free") { plan = "Free" }
            else { plan = nil }
            if let plan { out.append(AIDetectedPlan(provider: .claude, plan: plan)) }
        }
        for home in AICodexHome.discover(home: NSHomeDirectory(), additionalHomes: extra) {
            let file = URL(fileURLWithPath: home.path).appendingPathComponent("auth.json")
            guard let data = try? Data(contentsOf: file),
                  let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let tokens = root["tokens"] as? [String: Any], let jwt = tokens["id_token"] as? String else { continue }
            let seg = jwt.split(separator: ".")
            guard seg.count >= 2 else { continue }
            var b64 = String(seg[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            b64 += String(repeating: "=", count: (4 - b64.count % 4) % 4)
            guard let payload = Data(base64Encoded: b64),
                  let claims = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
                  let auth = claims["https://api.openai.com/auth"] as? [String: Any],
                  let raw = auth["chatgpt_plan_type"] as? String, !raw.isEmpty else { continue }
            let plan: String
            switch raw.lowercased() {
            case "plus": plan = "Plus"
            case "pro": plan = "Pro"
            case "team": plan = "Team"
            case "free": plan = "Free"
            case "go": plan = "Go"
            case "enterprise": plan = "Enterprise"
            case let x where x.contains("business"): plan = "Business"
            default: plan = raw.capitalized
            }
            out.append(AIDetectedPlan(provider: .chatgpt, plan: plan))
            break
        }
        return out
    }

    // MARK: Claude (estimated from local token usage)

    private func scanClaude(now: Date) -> AIClaudeUsageReading {
        let home = NSHomeDirectory()
        let roots = [home + "/.claude/projects", home + "/.config/claude/projects"]
        let fm = FileManager.default
        let weekStart = now.addingTimeInterval(-7 * 86_400)
        var seenPaths = Set<String>()
        var all: [ClaudeEntry] = []
        var keys = Set<String>()
        for root in roots {
            guard let en = fm.enumerator(at: URL(fileURLWithPath: root),
                                         includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey],
                                         options: [.skipsHiddenFiles]) else { continue }
            for case let url as URL in en where url.pathExtension == "jsonl" {
                guard let v = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]),
                      v.isRegularFile == true, let m = v.contentModificationDate, m > weekStart else { continue }
                let size = v.fileSize ?? 0
                seenPaths.insert(url.path)
                let entries: [ClaudeEntry]
                if let c = claudeCache[url.path], c.mtime == m, c.size == size {
                    entries = c.entries
                } else {
                    entries = Self.parseClaude(url: url, since: weekStart)
                    claudeCache[url.path] = ClaudeFileCache(mtime: m, size: size, entries: entries)
                }
                for e in entries where e.date > weekStart && keys.insert(e.key).inserted { all.append(e) }
            }
        }
        for k in claudeCache.keys where !seenPaths.contains(k) { claudeCache[k] = nil }
        all.sort { $0.date < $1.date }

        var reading = AIClaudeUsageReading()
        reading.hasData = !all.isEmpty
        reading.weekTokens = all.reduce(0) { $0 + $1.tokens }
        reading.weekCacheTokens = all.reduce(0) { $0 + $1.cache }

        // Blocks: start at the hour floor of the first message, last 5h, a gap of 5h+ starts a new one.
        let cal = Calendar.current
        var start: Date?
        var last: Date?
        var blockTokens = 0
        var blockCache = 0
        var firstInBlock: Date?
        var peak = 0
        var completed = 0
        var totals: [Int] = []
        for e in all {
            if let s = start, let l = last, e.date < s.addingTimeInterval(5 * 3600), e.date.timeIntervalSince(l) < 5 * 3600 {
                blockTokens += e.tokens; blockCache += e.cache; last = e.date
            } else {
                if start != nil { peak = max(peak, blockTokens); completed += 1; totals.append(blockTokens) }
                let comps = cal.dateComponents([.year, .month, .day, .hour], from: e.date)
                start = cal.date(from: comps) ?? e.date
                last = e.date; blockTokens = e.tokens; blockCache = e.cache; firstInBlock = e.date
            }
        }
        if let s = start, s.addingTimeInterval(5 * 3600) <= now { peak = max(peak, blockTokens); completed += 1; totals.append(blockTokens) }
        reading.peakBlockTokens = peak
        reading.completedBlocks = completed
        reading.completedTotals = totals
        if let s = start, let l = last, s.addingTimeInterval(5 * 3600) > now {
            reading.blockCacheTokens = blockCache
            reading.blockStart = s
            reading.blockEnd = s.addingTimeInterval(5 * 3600)
            reading.blockTokens = blockTokens
            let minutes = max(1, l.timeIntervalSince(firstInBlock ?? s) / 60)
            reading.burnPerMinute = Double(blockTokens) / minutes
        }
        return reading
    }

    private static func parseClaude(url: URL, since: Date) -> [ClaudeEntry] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        var out: [ClaudeEntry] = []
        var carry = Data()
        let needle = Data("\"output_tokens\"".utf8)
        while true {
            let more: Bool = autoreleasepool {
                guard let chunk = try? handle.read(upToCount: 512 * 1024), !chunk.isEmpty else { return false }
                var data = carry; data.append(chunk)
                var lines = data.split(separator: 0x0A, omittingEmptySubsequences: false).map { Data($0) }
                carry = lines.popLast() ?? Data()
                for line in lines where line.range(of: needle) != nil {
                    guard let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                          let msg = o["message"] as? [String: Any], msg["role"] as? String == "assistant",
                          let u = msg["usage"] as? [String: Any],
                          let d = date(o["timestamp"] as? String), d > since else { continue }
                    let n = AIAgentLogNumber.count(u["input_tokens"]) + AIAgentLogNumber.count(u["output_tokens"])
                    let c = AIAgentLogNumber.count(u["cache_creation_input_tokens"])
                    guard n + c > 0 else { continue }
                    let key = (msg["id"] as? String ?? UUID().uuidString) + ":" + (o["requestId"] as? String ?? "")
                    out.append(ClaudeEntry(date: d, tokens: n, cache: c, key: key))
                }
                return true
            }
            if !more { break }
        }
        if !carry.isEmpty, carry.range(of: needle) != nil,
           let o = (try? JSONSerialization.jsonObject(with: carry)) as? [String: Any],
           let msg = o["message"] as? [String: Any], let u = msg["usage"] as? [String: Any],
           let d = date(o["timestamp"] as? String), d > since {
            let n = AIAgentLogNumber.count(u["input_tokens"]) + AIAgentLogNumber.count(u["output_tokens"])
            let c = AIAgentLogNumber.count(u["cache_creation_input_tokens"])
            if n + c > 0 {
                out.append(ClaudeEntry(date: d, tokens: n, cache: c, key: (msg["id"] as? String ?? UUID().uuidString) + ":" + (o["requestId"] as? String ?? "")))
            }
        }
        return out
    }
}
