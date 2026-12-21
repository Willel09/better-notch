import Foundation

// Local-only log reader for Claude Code, Codex and OpenCode. No network.

struct AIUsage {
    var input = 0, output = 0, cacheRead = 0, cacheWrite = 0
    var total: Int { input + output + cacheRead + cacheWrite }
    static func + (a: AIUsage, b: AIUsage) -> AIUsage {
        AIUsage(input: a.input + b.input, output: a.output + b.output, cacheRead: a.cacheRead + b.cacheRead, cacheWrite: a.cacheWrite + b.cacheWrite)
    }
    static func - (a: AIUsage, b: AIUsage) -> AIUsage {
        AIUsage(input: a.input - b.input, output: a.output - b.output, cacheRead: a.cacheRead - b.cacheRead, cacheWrite: a.cacheWrite - b.cacheWrite)
    }
}

enum AITool: String, CaseIterable {
    case claude = "Claude Code", codex = "Codex", opencode = "OpenCode"
    var symbol: String {
        switch self { case .claude: return "sparkle"; case .codex: return "chevron.left.forwardslash.chevron.right"; case .opencode: return "terminal" }
    }
}

struct AIActiveSession: Identifiable {
    let id: String
    let tool: AITool
    let project: String
    let model: String
    let snippet: String
    let modified: Date
    var working: Bool { Date().timeIntervalSince(modified) < 20 }
}

struct AISnapshot {
    /// day string yyyy-MM-dd -> tool -> model -> usage
    var days: [String: [AITool: [String: AIUsage]]] = [:]
    var sessions: [AIActiveSession] = []
    var codexLimit: String? = nil
    var updated = Date()

    func todayUsage(_ tool: AITool) -> AIUsage {
        (days[AIFormat.dayKey(Date())]?[tool] ?? [:]).values.reduce(AIUsage(), +)
    }
    func todayTokens() -> Int { AITool.allCases.reduce(0) { $0 + todayUsage($1).total } }
    func tokens(on date: Date) -> Int {
        (days[AIFormat.dayKey(date)] ?? [:]).values.flatMap { $0.values }.reduce(0) { $0 + $1.total }
    }
    func todayCost() -> Double {
        var c = 0.0
        for (_, models) in days[AIFormat.dayKey(Date())] ?? [:] {
            for (m, u) in models { c += AIPricing.cost(model: m, usage: u) }
        }
        return c
    }
    func cost(_ tool: AITool) -> Double {
        (days[AIFormat.dayKey(Date())]?[tool] ?? [:]).reduce(0) { $0 + AIPricing.cost(model: $1.key, usage: $1.value) }
    }
}

enum AIFormat {
    private static let df: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX"); return f
    }()
    static func dayKey(_ d: Date) -> String { df.string(from: d) }
    static func tokens(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.0fk", Double(n) / 1_000) }
        return "\(n)"
    }
}

/// ESTIMATE only: USD per million tokens, public list prices by model family.
enum AIPricing {
    // (input, output, cacheRead, cacheWrite)
    static func rates(_ model: String) -> (Double, Double, Double, Double)? {
        let m = model.lowercased()
        if m.contains("opus") { return (15, 75, 1.5, 18.75) }
        if m.contains("sonnet") || m.contains("fable") { return (3, 15, 0.3, 3.75) }
        if m.contains("haiku") { return (1, 5, 0.1, 1.25) }
        if m.contains("mini") || m.contains("nano") { return (0.25, 2, 0.025, 0.25) }
        if m.contains("gpt") || m.contains("codex") || m.hasPrefix("o3") || m.hasPrefix("o4") { return (1.25, 10, 0.125, 1.25) }
        return nil
    }
    static func cost(model: String, usage u: AIUsage) -> Double {
        guard let r = rates(model) else { return 0 }
        return (Double(u.input) * r.0 + Double(u.output) * r.1 + Double(u.cacheRead) * r.2 + Double(u.cacheWrite) * r.3) / 1_000_000
    }
}

/// Reads logs incrementally. All state is touched only from `queue`.
final class AIAgentsEngine: @unchecked Sendable {
    private let queue = DispatchQueue(label: "betternotch.aiagents", qos: .utility)
    private let maxAge: TimeInterval = 8 * 86400
    private let fm = FileManager.default
    private let iso: ISO8601DateFormatter = { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f }()
    private let iso2 = ISO8601DateFormatter()

    private struct FileState {
        var offset: UInt64 = 0
        var cwd = ""
        var model = ""
        var snippet = ""
        var codexTotal = AIUsage()
        var mtime = Date.distantPast
    }
    private var files: [String: FileState] = [:]
    // aggregate
    private var agg: [String: [AITool: [String: AIUsage]]] = [:]
    private var seenClaude: [String: (day: String, model: String, usage: AIUsage)] = [:]
    private var codexLimit: String?
    private var openCodeDays: [String: [String: AIUsage]] = [:]
    private var openCodeSessions: [AIActiveSession] = []
    private var lastOpenCodeStamp = Date.distantPast
    private var lastOpenCodeScan = Date.distantPast
    private var home: String { NSHomeDirectory() }

    func refresh(_ done: @escaping @Sendable (AISnapshot) -> Void) {
        queue.async {
            autoreleasepool {
                self.scanClaude()
                self.scanCodex()
                self.scanOpenCode()
            }
            // Big first scans leave freed pages in the malloc zone; hand them back to the OS.
            malloc_zone_pressure_relief(nil, 0)
            var snap = AISnapshot()
            snap.days = self.agg
            for (day, models) in self.openCodeDays { snap.days[day, default: [:]][.opencode] = models }
            snap.codexLimit = self.codexLimit
            let now = Date()
            var sessions: [AIActiveSession] = []
            for (path, st) in self.files where now.timeIntervalSince(st.mtime) < 120 {
                let tool: AITool = path.contains("/.codex/") ? .codex : .claude
                var project = (st.cwd as NSString).lastPathComponent
                if project.isEmpty { project = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent }
                sessions.append(AIActiveSession(id: path, tool: tool, project: project, model: st.model, snippet: st.snippet, modified: st.mtime))
            }
            sessions += self.openCodeSessions
            snap.sessions = sessions.sorted { $0.modified > $1.modified }
            done(snap)
        }
    }

    // MARK: file helpers

    private func recentFiles(under root: String, maxDepth: Int = .max, match: (String) -> Bool) -> [(String, Date)] {
        guard let en = fm.enumerator(at: URL(fileURLWithPath: root), includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey], options: [.skipsHiddenFiles]) else { return [] }
        var out: [(String, Date)] = []
        let cutoff = Date().addingTimeInterval(-maxAge)
        for case let u as URL in en {
            if en.level >= maxDepth { en.skipDescendants() }
            guard match(u.lastPathComponent) else { continue }
            guard let v = try? u.resourceValues(forKeys: [.contentModificationDateKey]), let m = v.contentModificationDate, m > cutoff else { continue }
            out.append((u.path, m))
        }
        return out
    }

    /// Reads new complete lines since last offset.
    private func newLines(path: String, mtime: Date) -> [Data] {
        var st = files[path] ?? FileState()
        st.mtime = mtime
        defer { files[path] = st }
        guard let h = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        if size < st.offset { st = FileState(); st.mtime = mtime }
        if size == st.offset { return [] }
        try? h.seek(toOffset: st.offset)
        // Read at most 8 MB per pass so first scans of huge logs don't balloon memory; the rest comes next tick.
        let chunkSize = 8 << 20
        guard let data = try? h.read(upToCount: chunkSize), !data.isEmpty else { return [] }
        if data.count == chunkSize, data.lastIndex(of: 0x0A) == nil {
            // a single line longer than the chunk (e.g. inline image): skip past it
            st.offset += UInt64(data.count)
            return []
        }
        // only consume through the last newline
        guard let lastNL = data.lastIndex(of: 0x0A) else { return [] }
        let chunk = data[data.startIndex...lastNL]
        st.offset += UInt64(chunk.count)
        return chunk.split(separator: 0x0A, omittingEmptySubsequences: true).map { Data($0) }
    }

    private func parseDate(_ s: String?) -> Date? {
        guard let s else { return nil }
        return iso.date(from: s) ?? iso2.date(from: s)
    }

    private func add(_ tool: AITool, day: String, model: String, _ u: AIUsage) {
        agg[day, default: [:]][tool, default: [:]][model, default: AIUsage()] = (agg[day]?[tool]?[model] ?? AIUsage()) + u
    }

    private func snippet(_ s: String) -> String {
        let t = s.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        return String(t.prefix(90))
    }

    // MARK: Claude Code

    private static let assistantMarker = Data("\"type\":\"assistant\"".utf8)

    private func scanClaude() {
        let root = home + "/.claude/projects"
        for (path, m) in recentFiles(under: root, maxDepth: 2, match: { $0.hasSuffix(".jsonl") }) {
            for line in newLines(path: path, mtime: m) { autoreleasepool {
                // Fast path: only assistant lines carry usage. Skip huge user/tool lines (images, tool output)
                // without JSON-parsing them; read cwd once per file.
                let needCwd = files[path]?.cwd.isEmpty ?? true
                let isAssistant = line.count < 400_000 && line.range(of: Self.assistantMarker) != nil
                guard isAssistant || needCwd, line.count < 400_000 else { return }
                guard let o = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
                if needCwd, let cwd = o["cwd"] as? String { files[path]?.cwd = cwd }
                guard o["type"] as? String == "assistant", let msg = o["message"] as? [String: Any] else { return }
                let model = msg["model"] as? String ?? ""
                if model.hasPrefix("<") { return }
                if let content = msg["content"] as? [[String: Any]] {
                    for c in content where c["type"] as? String == "text" {
                        if let t = c["text"] as? String, !t.isEmpty { files[path]?.snippet = snippet(t) }
                    }
                }
                files[path]?.model = model
                guard let u = msg["usage"] as? [String: Any] else { return }
                let usage = AIUsage(input: u["input_tokens"] as? Int ?? 0, output: u["output_tokens"] as? Int ?? 0,
                                    cacheRead: u["cache_read_input_tokens"] as? Int ?? 0, cacheWrite: u["cache_creation_input_tokens"] as? Int ?? 0)
                let day = AIFormat.dayKey(parseDate(o["timestamp"] as? String) ?? Date())
                let mid = (msg["id"] as? String).map { path + "#" + $0 }
                if let mid, let old = seenClaude[mid] {
                    // streamed duplicate: replace with the latest values
                    add(.claude, day: old.day, model: old.model, AIUsage() - old.usage)
                }
                add(.claude, day: day, model: model, usage)
                if let mid { seenClaude[mid] = (day, model, usage) } }
            }
        }
    }

    // MARK: Codex

    private func scanCodex() {
        let root = home + "/.codex/sessions"
        guard fm.fileExists(atPath: root) else { return }
        for (path, m) in recentFiles(under: root, match: { $0.hasPrefix("rollout-") && $0.hasSuffix(".jsonl") }) {
            for line in newLines(path: path, mtime: m) {
                guard let o = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      let p = o["payload"] as? [String: Any] else { continue }
                let kind = o["type"] as? String
                if kind == "session_meta", let cwd = p["cwd"] as? String { files[path]?.cwd = cwd }
                if kind == "turn_context" {
                    if let model = p["model"] as? String { files[path]?.model = model }
                    if files[path]?.cwd.isEmpty ?? false, let cwd = p["cwd"] as? String { files[path]?.cwd = cwd }
                }
                if kind == "response_item", p["role"] as? String == "assistant",
                   let c = p["content"] as? [[String: Any]] {
                    for part in c { if let t = part["text"] as? String, !t.isEmpty { files[path]?.snippet = snippet(t) } }
                }
                if kind == "event_msg", p["type"] as? String == "agent_message", let t = p["message"] as? String { files[path]?.snippet = snippet(t) }
                guard kind == "event_msg", p["type"] as? String == "token_count" else { continue }
                if let rl = p["rate_limits"] as? [String: Any], let prim = rl["primary"] as? [String: Any],
                   let pct = (prim["used_percent"] as? Double) ?? (prim["used_percent"] as? Int).map(Double.init) {
                    codexLimit = String(format: "%.0f%% of limit used", pct)
                }
                guard let info = p["info"] as? [String: Any], let tot = info["total_token_usage"] as? [String: Any] else { continue }
                let inp = tot["input_tokens"] as? Int ?? 0
                let cached = tot["cached_input_tokens"] as? Int ?? 0
                let cw = tot["cache_write_input_tokens"] as? Int ?? 0
                let out = (tot["output_tokens"] as? Int ?? 0)
                var totalU = AIUsage(input: max(0, inp - cached), output: out, cacheRead: cached, cacheWrite: cw)
                // some builds only report total_tokens
                if totalU.total == 0, let t = tot["total_tokens"] as? Int { totalU.input = t }
                let prev = files[path]?.codexTotal ?? AIUsage()
                let delta = totalU - prev
                files[path]?.codexTotal = totalU
                if delta.total <= 0 { continue }
                let day = AIFormat.dayKey(parseDate(o["timestamp"] as? String) ?? Date())
                add(.codex, day: day, model: files[path]?.model ?? "gpt", delta)
            }
        }
    }

    // MARK: OpenCode (SQLite via the system sqlite3 CLI, read-only)

    private func sqlite(_ db: String, _ sql: String) -> [[String]] {
        let r = Shell.run("/usr/bin/sqlite3", ["-readonly", "-separator", "\u{1F}", db, sql])
        guard r.status == 0, !r.out.isEmpty else { return [] }
        return r.out.split(separator: "\n", omittingEmptySubsequences: true).map { $0.split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init) }
    }

    private func scanOpenCode() {
        let db = home + "/.local/share/opencode/opencode.db"
        guard fm.fileExists(atPath: db) else { return }
        // The aggregate query is not cheap: only rerun when the database (or its WAL) changed,
        // and at most every 15s while OpenCode is busy writing.
        let stamp = [db, db + "-wal"].compactMap { (try? fm.attributesOfItem(atPath: $0)[.modificationDate]) as? Date }.max() ?? .distantPast
        let now = Date()
        if stamp == lastOpenCodeStamp || now.timeIntervalSince(lastOpenCodeScan) < 15 {
            // still expire "active" sessions on time
            openCodeSessions.removeAll { now.timeIntervalSince($0.modified) > 120 }
            return
        }
        lastOpenCodeStamp = stamp
        lastOpenCodeScan = now
        let since = Int((Date().timeIntervalSince1970 - maxAge) * 1000)
        let rows = sqlite(db, """
        select date(time_created/1000,'unixepoch','localtime'), coalesce(json_extract(data,'$.model.id'),''),
          sum(coalesce(json_extract(data,'$.tokens.input'),0)), sum(coalesce(json_extract(data,'$.tokens.output'),0)+coalesce(json_extract(data,'$.tokens.reasoning'),0)),
          sum(coalesce(json_extract(data,'$.tokens.cache.read'),0)), sum(coalesce(json_extract(data,'$.tokens.cache.write'),0))
        from session_message where type='assistant' and time_created > \(since) group by 1,2;
        """)
        var days: [String: [String: AIUsage]] = [:]
        for r in rows where r.count >= 6 {
            days[r[0], default: [:]][r[1]] = AIUsage(input: Int(r[2]) ?? 0, output: Int(r[3]) ?? 0, cacheRead: Int(r[4]) ?? 0, cacheWrite: Int(r[5]) ?? 0)
        }
        openCodeDays = days
        let cutoff = Int((Date().timeIntervalSince1970 - 120) * 1000)
        let act = sqlite(db, "select id, directory, coalesce(json_extract(model,'$.id'),''), time_updated, replace(coalesce(title,''),char(10),' ') from session_v2 where time_updated > \(cutoff) and parent_id is null order by time_updated desc limit 8;")
        openCodeSessions = act.compactMap { r in
            guard r.count >= 5, let t = Double(r[3]) else { return nil }
            return AIActiveSession(id: "oc:" + r[0], tool: .opencode, project: (r[1] as NSString).lastPathComponent, model: r[2], snippet: snippet(r[4]), modified: Date(timeIntervalSince1970: t / 1000))
        }
    }
}
