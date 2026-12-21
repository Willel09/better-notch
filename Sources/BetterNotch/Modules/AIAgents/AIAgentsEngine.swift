import Darwin
import Foundation

// Local-only agent log reader. No network.

struct AIUsage: Equatable {
    var input = 0, output = 0, cacheRead = 0, cacheWrite = 0
    var total: Int { [input, output, cacheRead, cacheWrite].reduce(0, Self.sum) }
    static func + (a: AIUsage, b: AIUsage) -> AIUsage {
        AIUsage(input: sum(a.input, b.input), output: sum(a.output, b.output),
                cacheRead: sum(a.cacheRead, b.cacheRead), cacheWrite: sum(a.cacheWrite, b.cacheWrite))
    }
    static func += (a: inout AIUsage, b: AIUsage) { a = a + b }
    static func - (a: AIUsage, b: AIUsage) -> AIUsage {
        AIUsage(input: max(0, a.input - b.input), output: max(0, a.output - b.output),
                cacheRead: max(0, a.cacheRead - b.cacheRead), cacheWrite: max(0, a.cacheWrite - b.cacheWrite))
    }

    static func sum(_ lhs: Int, _ rhs: Int) -> Int {
        let (value, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? .max : value
    }
}

enum AITool: String, CaseIterable {
    case claude = "Claude Code", codex = "Codex", opencode = "OpenCode", copilot = "Copilot CLI", cursor = "Cursor"
    var symbol: String {
        switch self {
        case .claude: return "sparkle"
        case .codex: return "chevron.left.forwardslash.chevron.right"
        case .opencode: return "terminal"
        case .copilot: return "chevron.left.forwardslash.chevron.right"
        case .cursor: return "cursorarrow"
        }
    }
}

struct AIActiveSession: Identifiable, Equatable {
    let id: String
    let tool: AITool
    let project: String
    let model: String
    let snippet: String
    let modified: Date
    let working: Bool
    var profile: String? = nil
}

struct AISnapshot: Equatable {
    /// day string yyyy-MM-dd -> tool -> model -> usage
    var days: [String: [AITool: [String: AIUsage]]] = [:]
    var sessions: [AIActiveSession] = []
    var codexLimits: [String] = []
    var today = AIFormat.dayKey(Date())

    func todayUsage(_ tool: AITool) -> AIUsage {
        (days[today]?[tool] ?? [:]).values.reduce(AIUsage(), +)
    }
    func todayTokens() -> Int { AITool.allCases.reduce(0) { AIUsage.sum($0, todayUsage($1).total) } }
    func tokens(on date: Date) -> Int {
        (days[AIFormat.dayKey(date)] ?? [:]).values.flatMap { $0.values }.reduce(0) { AIUsage.sum($0, $1.total) }
    }
    func todayCost() -> Double {
        var c = 0.0
        for (_, models) in days[today] ?? [:] {
            for (m, u) in models { c += AIPricing.cost(model: m, usage: u) }
        }
        return c
    }
    func cost(_ tool: AITool) -> Double {
        (days[today]?[tool] ?? [:]).reduce(0) { $0 + AIPricing.cost(model: $1.key, usage: $1.value) }
    }
}

enum AIFormat {
    static func dayKey(_ d: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        let parts = calendar.dateComponents([.year, .month, .day], from: d)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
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
    struct Sources: Equatable, Sendable {
        var codexHomes: [String] = []
        var cursorStreams: [String] = []
    }

    private let queue = DispatchQueue(label: "betternotch.aiagents", qos: .utility)
    private let maxAge: TimeInterval = 8 * 86400
    private let fm = FileManager.default
    private let iso: ISO8601DateFormatter = { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f }()
    private let iso2 = ISO8601DateFormatter()

    private struct Candidate {
        let tool: AITool
        var codexHome: AICodexHome?
        var project = ""
        var cursorStream = false
    }

    private struct FileState {
        var offset: UInt64 = 0
        var partial = Data()
        var skippingLine = false
        var device: dev_t
        var inode: ino_t
        var cwd = ""
        var model = ""
        var snippet = ""
        var codexTotal = AIUsage()
        var codexLimits: [String: AICodexLimitObservation] = [:]
        var transcript = AIAgentTranscriptState()
        var usage: [String: [String: AIUsage]] = [:]
        var claudeMessages: [String: (day: String, model: String, usage: AIUsage)] = [:]
        var mtime = Date.distantPast
    }
    private var files: [String: FileState] = [:]
    private var candidates: [String: Candidate] = [:]
    private var sources = Sources()
    private var lastDiscovery = -Double.infinity
    private var oldestDay = ""
    private var openCodeDays: [String: [String: AIUsage]] = [:]
    private var openCodeSessions: [AIActiveSession] = []
    private var lastOpenCodeStamp: [Date?]?
    private var lastOpenCodeScan = -Double.infinity
    private let home: String
    private let environment: [String: String]

    init(home: String = NSHomeDirectory(), environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.home = home
        self.environment = environment
    }

    func refresh(sources: Sources = Sources(), progress: Progress = Progress(),
                 _ done: @escaping @Sendable (AISnapshot) -> Void) {
        queue.async {
            autoreleasepool {
                if self.sources != sources {
                    self.sources = sources
                    self.lastDiscovery = -Double.infinity
                }
                let now = Date()
                let uptime = ProcessInfo.processInfo.systemUptime
                let cutoff = now.addingTimeInterval(-self.maxAge)
                self.scanLogs(cutoff: cutoff, uptime: uptime, progress: progress)
                guard !progress.isCancelled else { done(AISnapshot()); return }
                self.scanOpenCode(now: now, uptime: uptime)
                guard !progress.isCancelled else { done(AISnapshot()); return }

                var snap = AISnapshot()
                for (day, models) in self.openCodeDays where day >= self.oldestDay {
                    snap.days[day, default: [:]][.opencode] = models
                }
                var codexLimits: [AICodexHome: [String: AICodexLimitObservation]] = [:]
                var sessions = self.openCodeSessions.map { session in
                    AIActiveSession(id: session.id, tool: .opencode, project: session.project, model: session.model,
                                    snippet: session.snippet, modified: session.modified,
                                    working: now.timeIntervalSince(session.modified) < 20)
                }
                for (path, candidate) in self.candidates {
                    guard let st = self.files[path] else { continue }
                    for (day, models) in st.usage where day >= self.oldestDay {
                        for (model, usage) in models {
                            snap.days[day, default: [:]][candidate.tool, default: [:]][model, default: AIUsage()] += usage
                        }
                    }
                    if let codexHome = candidate.codexHome, !st.codexLimits.isEmpty {
                        for limit in st.codexLimits.values { limit.keepLatest(in: &codexLimits[codexHome, default: [:]]) }
                    }
                    let isTranscript = candidate.tool == .copilot || candidate.tool == .cursor
                    guard now.timeIntervalSince(st.mtime) < 120, !isTranscript || st.transcript.hasSession else { continue }
                    var project = (st.cwd as NSString).lastPathComponent
                    if project.isEmpty {
                        project = candidate.project.isEmpty
                            ? ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
                            : candidate.project
                    }
                    let sessionID: String
                    if candidate.tool == .cursor, !st.transcript.sessionID.isEmpty {
                        sessionID = "cursor:" + st.transcript.sessionID
                    } else if candidate.tool == .cursor, !candidate.cursorStream {
                        sessionID = "cursor:" + URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
                    } else {
                        sessionID = path
                    }
                    sessions.append(AIActiveSession(id: sessionID, tool: candidate.tool, project: project, model: st.model,
                                                     snippet: st.snippet, modified: st.mtime,
                                                     working: !st.transcript.turnEnded && now.timeIntervalSince(st.mtime) < 20,
                                                     profile: candidate.codexHome?.label))
                }
                snap.codexLimits = AICodexLimitObservation.summaries(codexLimits, now: now)
                var seenSessionIDs = Set<String>()
                snap.sessions = sessions.sorted { a, b in
                    if a.modified != b.modified { return a.modified > b.modified }
                    if a.id != b.id { return a.id < b.id }
                    return !a.model.isEmpty && b.model.isEmpty
                }.filter { seenSessionIDs.insert($0.id).inserted }
                done(snap)
            }
        }
    }

    // MARK: file helpers

    private func recentFiles(under root: String, cutoff: Date, minDepth: Int = 1, maxDepth: Int = .max,
                             match: (String) -> Bool) -> [String] {
        guard let en = fm.enumerator(at: URL(fileURLWithPath: root), includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey], options: [.skipsHiddenFiles]) else { return [] }
        var out: [String] = []
        for case let u as URL in en {
            if en.level >= maxDepth { en.skipDescendants() }
            guard en.level >= minDepth, match(u.lastPathComponent) else { continue }
            guard let v = try? u.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                  v.isRegularFile == true, let m = v.contentModificationDate, m > cutoff else { continue }
            out.append(u.path)
        }
        return out
    }

    private func scanLogs(cutoff: Date, uptime: TimeInterval, progress: Progress) {
        let day = AIFormat.dayKey(cutoff)
        if day != oldestDay {
            oldestDay = day
            for path in candidates.keys {
                guard var state = files[path] else { continue }
                state.usage = state.usage.filter { $0.key >= day }
                state.claudeMessages = state.claudeMessages.filter { $0.value.day >= day }
                files[path] = state
            }
        }
        if uptime - lastDiscovery >= 15 {
            lastDiscovery = uptime
            let previous = candidates
            candidates.removeAll(keepingCapacity: true)
            for path in recentFiles(under: home + "/.claude/projects", cutoff: cutoff, maxDepth: 2,
                                    match: { $0.hasSuffix(".jsonl") }) {
                candidates[path] = Candidate(tool: .claude)
            }
            for codexHome in AICodexHome.discover(home: home, environment: environment, additionalHomes: sources.codexHomes) {
                for path in recentFiles(under: codexHome.sessionsPath, cutoff: cutoff,
                                        match: { $0.hasPrefix("rollout-") && $0.hasSuffix(".jsonl") }) {
                    candidates[path] = Candidate(tool: .codex, codexHome: codexHome)
                }
            }
            let copilotRoot = AIAgentTranscriptSources.copilotRoot(home: home, environment: environment)
            for path in recentFiles(under: copilotRoot, cutoff: cutoff, minDepth: 2, maxDepth: 2,
                                    match: { $0 == "events.jsonl" }) {
                candidates[path] = Candidate(tool: .copilot)
            }
            let cursorRoot = AIAgentTranscriptSources.cursorRoot(home: home)
            for path in recentFiles(under: cursorRoot, cutoff: cutoff, maxDepth: 4, match: { $0.hasSuffix(".jsonl") }) {
                guard let project = AIAgentTranscriptSources.cursorProject(path: path, root: cursorRoot) else { continue }
                candidates[path] = Candidate(tool: .cursor, project: project)
            }
            for path in sources.cursorStreams {
                guard let file = AIAgentTranscriptSources.localFile(path: path, home: home, after: cutoff),
                      candidates[file.path] == nil else { continue }
                candidates[file.path] = Candidate(tool: .cursor, project: file.deletingPathExtension().lastPathComponent,
                                                  cursorStream: true)
            }
            for path in previous.keys where candidates[path] == nil || candidates[path]?.tool != previous[path]?.tool ||
                candidates[path]?.cursorStream != previous[path]?.cursorStream {
                files[path] = nil
            }
        }
        for (path, candidate) in candidates {
            if progress.isCancelled { return }
            autoreleasepool { scanLog(path, candidate: candidate, progress: progress) }
        }
    }

    private func scanLog(_ path: String, candidate: Candidate, progress: Progress) {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else {
            files[path] = nil
            return
        }
        let mtime = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) +
                         Double(info.st_mtimespec.tv_nsec) / 1e9)
        if let st = files[path], st.device == info.st_dev, st.inode == info.st_ino,
           st.offset == UInt64(info.st_size), st.mtime == mtime { return }
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else { return }
        let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? h.close() }
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else { return }
        let openedMtime = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) +
                               Double(info.st_mtimespec.tv_nsec) / 1e9)
        var st = files.removeValue(forKey: path) ?? FileState(device: info.st_dev, inode: info.st_ino)
        defer { files[path] = st }
        let size = UInt64(info.st_size)
        if st.device != info.st_dev || st.inode != info.st_ino || size < st.offset ||
            (size == st.offset && openedMtime != st.mtime) {
            st = FileState(device: info.st_dev, inode: info.st_ino)
        }
        st.mtime = openedMtime
        guard (try? h.seek(toOffset: st.offset)) != nil else { return }
        var remaining = Int(min(UInt64(8 << 20), UInt64(info.st_size) - st.offset))
        while remaining > 0, !progress.isCancelled {
            let count = autoreleasepool {
                guard let chunk = try? h.read(upToCount: min(remaining, 256 << 10)), !chunk.isEmpty else { return 0 }
                chunk.withUnsafeBytes { bytes in
                    guard let base = bytes.baseAddress else { return }
                    var start = 0
                    while let delimiter = memchr(base + start, 0x0A, bytes.count - start) {
                        let newline = UnsafeRawPointer(delimiter) - base
                        let line = chunk[start..<newline]
                        if !st.skippingLine, st.partial.count + line.count <= 4 << 20 {
                            if st.partial.isEmpty {
                                parseLine(line, candidate: candidate, state: &st)
                            } else {
                                st.partial.append(line)
                                let complete = st.partial
                                parseLine(complete, candidate: candidate, state: &st)
                            }
                        }
                        st.partial.removeAll()
                        st.skippingLine = false
                        start = newline + 1
                    }
                    if !st.skippingLine {
                        if st.partial.count + chunk.count - start > 4 << 20 {
                            st.partial.removeAll()
                            st.skippingLine = true
                        } else {
                            st.partial.append(chunk[start...])
                        }
                    }
                }
                return chunk.count
            }
            guard count > 0 else { break }
            st.offset += UInt64(count)
            remaining -= count
        }
    }

    private func parseDate(_ s: String?) -> Date? {
        guard let s else { return nil }
        return iso.date(from: s) ?? iso2.date(from: s)
    }

    private func snippet(_ s: String) -> String {
        let start = s.firstIndex { !$0.isWhitespace } ?? s.endIndex
        let t = s[start...].prefix(90).replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        return String(t.prefix(90))
    }

    // MARK: Claude Code

    private static let assistantMarker = Data("\"assistant\"".utf8)
    private static let escapedUnicode = Data("\\u".utf8)
    private static let codexMarkers = ["session_meta", "turn_context", "agent_message", "token_count"]
        .map { Data("\"\($0)\"".utf8) }
    private static let copilotMarkers = ["session.start", "session.resume", "session.model_change", "user.message",
                                         "assistant.turn_start", "assistant.turn_end", "session.idle", "session.shutdown",
                                         "assistant.message", "assistant.usage", "session.usage_checkpoint"]
        .map { Data("\"\($0)\"".utf8) }
    private static let cursorMarkers = ["assistant", "user", "turn_ended", "system", "result"]
        .map { Data("\"\($0)\"".utf8) }

    private func parseLine(_ line: Data, candidate: Candidate, state: inout FileState) {
        guard !line.isEmpty else { return }
        let relevant: Bool
        switch candidate.tool {
        case .claude: relevant = state.cwd.isEmpty || line.range(of: Self.assistantMarker) != nil
        case .codex:
            relevant = line.range(of: Self.assistantMarker) != nil || Self.codexMarkers.contains { line.range(of: $0) != nil }
        case .copilot: relevant = Self.copilotMarkers.contains { line.range(of: $0) != nil }
        case .cursor: relevant = Self.cursorMarkers.contains { line.range(of: $0) != nil }
        case .opencode: return
        }
        guard relevant || line.range(of: Self.escapedUnicode) != nil else { return }
        autoreleasepool {
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
            switch candidate.tool {
            case .claude:
                parseClaude(object, state: &state)
            case .codex:
                parseCodex(object, state: &state)
            case .copilot, .cursor:
                parseTranscript(object, candidate: candidate, state: &state)
            case .opencode:
                break
            }
        }
    }

    private func parseTranscript(_ object: [String: Any], candidate: Candidate, state: inout FileState) {
        if candidate.tool == .copilot {
            for sample in state.transcript.consumeCopilot(object, parseDate: parseDate) {
                addFileUsage(sample.usage, at: sample.date, model: sample.model, state: &state)
            }
        } else if let sample = state.transcript.consumeCursor(object, isStream: candidate.cursorStream,
                                                              fallbackDate: state.mtime, parseDate: parseDate) {
            addFileUsage(sample.usage, at: sample.date, model: sample.model, state: &state)
        }
        state.cwd = state.transcript.cwd
        state.model = state.transcript.model
        state.snippet = snippet(state.transcript.assistantText)
    }

    private func addFileUsage(_ usage: AIUsage, at timestamp: Date, model: String, state: inout FileState) {
        let day = AIFormat.dayKey(timestamp)
        guard day >= oldestDay else { return }
        state.usage[day, default: [:]][model, default: AIUsage()] += usage
    }

    private func parseClaude(_ o: [String: Any], state: inout FileState) {
        if state.cwd.isEmpty, let cwd = o["cwd"] as? String { state.cwd = cwd }
        guard o["type"] as? String == "assistant", let msg = o["message"] as? [String: Any] else { return }
        let model = msg["model"] as? String ?? ""
        if model.hasPrefix("<") { return }
        if let content = msg["content"] as? [[String: Any]] {
            for c in content where c["type"] as? String == "text" {
                if let t = c["text"] as? String, !t.isEmpty { state.snippet = snippet(t) }
            }
        }
        state.model = model
        guard let u = msg["usage"] as? [String: Any] else { return }
        let usage = AIUsage(input: AIAgentLogNumber.count(u["input_tokens"]), output: AIAgentLogNumber.count(u["output_tokens"]),
                            cacheRead: AIAgentLogNumber.count(u["cache_read_input_tokens"]),
                            cacheWrite: AIAgentLogNumber.count(u["cache_creation_input_tokens"]))
        let day = AIFormat.dayKey(parseDate(o["timestamp"] as? String) ?? state.mtime)
        guard day >= oldestDay else { return }
        if let mid = msg["id"] as? String, !mid.isEmpty {
            if let old = state.claudeMessages[mid] {
                let remainder = (state.usage[old.day]?[old.model] ?? AIUsage()) - old.usage
                state.usage[old.day]?[old.model] = remainder.total == 0 ? nil : remainder
            }
            state.claudeMessages[mid] = (day, model, usage)
        }
        state.usage[day, default: [:]][model, default: AIUsage()] += usage
    }

    // MARK: Codex

    private func parseCodex(_ o: [String: Any], state: inout FileState) {
        guard let p = o["payload"] as? [String: Any] else { return }
        let kind = o["type"] as? String
        if kind == "session_meta", let cwd = p["cwd"] as? String { state.cwd = cwd }
        if kind == "turn_context" {
            if let model = p["model"] as? String { state.model = model }
            if state.cwd.isEmpty, let cwd = p["cwd"] as? String { state.cwd = cwd }
        }
        if kind == "response_item", p["role"] as? String == "assistant",
           let c = p["content"] as? [[String: Any]] {
            for part in c { if let t = part["text"] as? String, !t.isEmpty { state.snippet = snippet(t) } }
        }
        if kind == "event_msg", p["type"] as? String == "agent_message", let t = p["message"] as? String { state.snippet = snippet(t) }
        guard kind == "event_msg", p["type"] as? String == "token_count" else { return }
        let timestamp = parseDate(o["timestamp"] as? String) ?? state.mtime
        if let observation = AICodexLimitObservation(rateLimits: p["rate_limits"], observedAt: timestamp) {
            observation.keepLatest(in: &state.codexLimits)
        }
        guard let info = p["info"] as? [String: Any], let tot = info["total_token_usage"] as? [String: Any] else { return }
        let inp = AIAgentLogNumber.count(tot["input_tokens"])
        let cached = min(inp, AIAgentLogNumber.count(tot["cached_input_tokens"]))
        let cw = AIAgentLogNumber.count(tot["cache_write_input_tokens"])
        let out = AIAgentLogNumber.count(tot["output_tokens"])
        var totalU = AIUsage(input: max(0, inp - cached), output: out, cacheRead: cached, cacheWrite: cw)
        // Some builds only report total_tokens.
        if totalU.total == 0 { totalU.input = AIAgentLogNumber.count(tot["total_tokens"]) }
        guard totalU.total > 0, totalU != state.codexTotal else { return }
        // Prefer cumulative deltas so gaps in token-count events don't lose usage.
        let delta = totalU.total < state.codexTotal.total ? totalU : totalU - state.codexTotal
        state.codexTotal = totalU
        guard delta.total > 0 else { return }
        addFileUsage(delta, at: timestamp, model: state.model, state: &state)
    }

    // MARK: OpenCode (SQLite via the system sqlite3 CLI, read-only)

    private func scanOpenCode(now: Date, uptime: TimeInterval) {
        let db = home + "/.local/share/opencode/opencode.db"
        openCodeSessions.removeAll { now.timeIntervalSince($0.modified) >= 120 }
        guard uptime - lastOpenCodeScan >= 15 else { return }
        let stamp = [db, db + "-wal"].map { path -> Date? in
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            return Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) +
                        Double(info.st_mtimespec.tv_nsec) / 1e9)
        }
        lastOpenCodeScan = uptime
        guard stamp[0] != nil else {
            lastOpenCodeStamp = nil
            openCodeDays = [:]
            openCodeSessions = []
            return
        }
        guard stamp != lastOpenCodeStamp else { return }
        let since = Int((now.timeIntervalSince1970 - maxAge) * 1000)
        let cutoff = Int((now.timeIntervalSince1970 - 120) * 1000)
        let result = Shell.run("/usr/bin/sqlite3", ["-batch", "-bail", "-readonly", "-cmd", ".timeout 1500", "-separator", "\u{1F}", db, """
        begin;
        select 'usage', date(time_created/1000,'unixepoch','localtime'), coalesce(json_extract(data,'$.model.id'),''),
          sum(coalesce(json_extract(data,'$.tokens.input'),0)), sum(coalesce(json_extract(data,'$.tokens.output'),0)+coalesce(json_extract(data,'$.tokens.reasoning'),0)),
          sum(coalesce(json_extract(data,'$.tokens.cache.read'),0)), sum(coalesce(json_extract(data,'$.tokens.cache.write'),0))
        from session_message where type='assistant' and time_created > \(since) group by 2,3;
        select 'session', id, directory, coalesce(json_extract(model,'$.id'),''), time_updated,
          replace(coalesce(title,''),char(10),' ') from session_v2
          where time_updated > \(cutoff) and parent_id is null order by time_updated desc limit 8;
        commit;
        """])
        // A locked database or failed read must not overwrite previously counted usage.
        guard result.status == 0 else { return }
        lastOpenCodeStamp = stamp
        var days: [String: [String: AIUsage]] = [:]
        var sessions: [AIActiveSession] = []
        for line in result.out.split(separator: "\n") {
            let r = line.split(separator: "\u{1F}", omittingEmptySubsequences: false)
            if r.first == "usage", r.count == 7 {
                days[String(r[1]), default: [:]][String(r[2])] = AIUsage(
                    input: max(0, Int(r[3]) ?? 0), output: max(0, Int(r[4]) ?? 0),
                    cacheRead: max(0, Int(r[5]) ?? 0), cacheWrite: max(0, Int(r[6]) ?? 0))
            } else if r.first == "session", r.count >= 6, let t = Double(r[4]) {
                let modified = Date(timeIntervalSince1970: t / 1000)
                sessions.append(AIActiveSession(id: "oc:" + r[1], tool: .opencode,
                                                project: (String(r[2]) as NSString).lastPathComponent,
                                                model: String(r[3]), snippet: snippet(String(r[5])), modified: modified,
                                                working: now.timeIntervalSince(modified) < 20))
            }
        }
        openCodeDays = days
        openCodeSessions = sessions
    }
}
