import CoreFoundation
import Foundation

enum AIAgentTranscriptSources {
    static func copilotRoot(home: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        let configured = environment["COPILOT_HOME"].flatMap { localURL(path: $0, home: home) }
        let root = configured ?? URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent(".copilot")
        return root.appendingPathComponent("session-state").resolvingSymlinksInPath().path
    }

    static func cursorRoot(home: String) -> String {
        URL(fileURLWithPath: home).appendingPathComponent(".cursor/projects").path
    }

    static func localFile(path: String, home: String, after cutoff: Date) -> URL? {
        guard let file = localURL(path: path, home: home)?.resolvingSymlinksInPath(),
              let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
              info.isRegularFile == true, let modified = info.contentModificationDate, modified > cutoff else { return nil }
        return file
    }

    static func localURL(path: String, home: String) -> URL? {
        if path.hasPrefix("/") { return URL(fileURLWithPath: path) }
        guard path.hasPrefix("~/") else { return nil }
        return URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent(String(path.dropFirst(2)))
    }

    static func cursorProject(path: String, root: String) -> String? {
        let relative: Substring
        if path.hasPrefix(root + "/") {
            relative = path.dropFirst(root.count + 1)
        } else {
            let canonicalPath = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            let canonicalRoot = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
            guard canonicalPath.hasPrefix(canonicalRoot + "/") else { return nil }
            relative = canonicalPath.dropFirst(canonicalRoot.count + 1)
        }
        let parts = relative.split(separator: "/")
        guard (parts.count == 3 || parts.count == 4), parts[1] == "agent-transcripts",
              let file = parts.last, file.hasSuffix(".jsonl") else { return nil }
        if parts.count == 4, file.dropLast(".jsonl".count) != parts[2] { return nil }
        return String(parts[0])
    }
}

struct AIAgentTranscriptState {
    struct Sample {
        let date: Date
        let model: String
        let usage: AIUsage
    }

    var cwd = ""
    var model = ""
    var assistantText = ""
    var turnEnded = false
    var hasSession = false
    var sessionID = ""
    private var seenCalls: Set<String> = []
    private var copilotTotals: [String: AIUsage] = [:]
    private var copilotWatermarks: [String: Int] = [:]

    // github/copilot-sdk: nodejs/src/generated/session-events.ts
    mutating func consumeCopilot(_ event: [String: Any], parseDate: (String?) -> Date?) -> [Sample] {
        guard let kind = event["type"] as? String, let data = event["data"] as? [String: Any] else { return [] }
        if event["checkpoint"] as? Bool == true, kind != "session.usage_checkpoint" { return [] }
        hasSession = true
        switch kind {
        case "session.start", "session.resume":
            turnEnded = false
            if let context = data["context"] as? [String: Any], let directory = context["cwd"] as? String {
                cwd = directory
            }
            if let selectedModel = data["selectedModel"] as? String { model = selectedModel }
        case "session.model_change":
            if let newModel = data["newModel"] as? String { model = newModel }
        case "user.message", "assistant.turn_start":
            turnEnded = false
        case "assistant.turn_end", "session.idle", "session.shutdown":
            turnEnded = true
        case "assistant.message":
            if let currentModel = data["model"] as? String { model = currentModel }
            if let content = data["content"] as? String { updateAssistantText(content) }
        default:
            break
        }

        guard let date = parseDate(event["occurredAt"] as? String) ?? parseDate(event["timestamp"] as? String) else {
            return []
        }
        switch kind {
        case "assistant.usage":
            guard let callModel = data["model"] as? String, !callModel.isEmpty,
                  let usage = Self.camelCaseUsage(data, inputIncludesCache: true) else { return [] }
            let accounting = data["accounting"] as? [String: Any]
            let source = accounting?["sourceSessionId"] as? String
            let sequence = AIAgentLogNumber.count(accounting?["sequence"])
            if let source, sequence > 0, sequence <= copilotWatermarks[source, default: 0] { return [] }
            let accountingID = (accounting?["usageId"] as? String).map { (source ?? "") + ":" + $0 }
            if let id = accountingID ?? (data["apiCallId"] as? String) ?? (event["id"] as? String),
               !seenCalls.insert(id).inserted { return [] }
            model = callModel
            copilotTotals[callModel, default: AIUsage()] = copilotTotals[callModel, default: AIUsage()] + usage
            return [Sample(date: date, model: callModel, usage: usage)]
        case "session.usage_checkpoint", "session.shutdown":
            let metrics = Self.copilotCheckpointTotals(data)
            guard !metrics.isEmpty else { return [] }
            if let watermarks = data["usageAccountingWatermarks"] as? [String: Any] {
                for (source, sequence) in watermarks {
                    copilotWatermarks[source] = max(copilotWatermarks[source, default: 0], AIAgentLogNumber.count(sequence))
                }
            }
            return metrics.compactMap { callModel, cumulative in
                let previous = copilotTotals[callModel, default: AIUsage()]
                let delta = AIUsage(input: max(0, cumulative.input - previous.input),
                                    output: max(0, cumulative.output - previous.output),
                                    cacheRead: max(0, cumulative.cacheRead - previous.cacheRead),
                                    cacheWrite: max(0, cumulative.cacheWrite - previous.cacheWrite))
                copilotTotals[callModel] = previous + delta
                return delta.total > 0 ? Sample(date: date, model: callModel, usage: delta) : nil
            }
        default:
            return []
        }
    }

    // Native transcripts have role/message.content and turn_ended markers; usage is in saved stream-json results.
    // See cursor forum topic 166592 and chenhg5/cc-connect#1810.
    mutating func consumeCursor(_ event: [String: Any], isStream: Bool, fallbackDate: Date,
                                parseDate: (String?) -> Date?) -> Sample? {
        let kind = event["type"] as? String
        if isStream, let id = event["session_id"] as? String { sessionID = id }
        if isStream, kind == "system", event["subtype"] as? String == "init" {
            hasSession = true
            if let directory = event["cwd"] as? String { cwd = directory }
            if let selectedModel = event["model"] as? String { model = selectedModel }
        }
        switch isStream ? kind : event["role"] as? String {
        case "user":
            hasSession = true
            turnEnded = false
        case "assistant":
            hasSession = true
            let message = event["message"] as? [String: Any]
            if let blocks = message?["content"] as? [[String: Any]] {
                for block in blocks where block["type"] as? String == "text" {
                    if let text = block["text"] as? String { updateAssistantText(text) }
                }
            }
        default:
            break
        }
        if kind == "turn_ended" || (isStream && kind == "result") {
            hasSession = true
            turnEnded = true
        }
        guard isStream, kind == "result", let counts = event["usage"] as? [String: Any],
              let usage = Self.camelCaseUsage(counts, inputIncludesCache: false) else { return nil }
        if let requestID = event["request_id"] as? String, !seenCalls.insert(requestID).inserted { return nil }
        let date = parseDate(event["timestamp"] as? String) ?? fallbackDate
        return Sample(date: date, model: model.isEmpty ? "Unknown" : model, usage: usage)
    }

    private mutating func updateAssistantText(_ text: String) {
        let excerpt = String(text.prefix(256)).trimmingCharacters(in: .whitespacesAndNewlines)
        if !excerpt.isEmpty { assistantText = excerpt }
    }

    private static func copilotCheckpointTotals(_ data: [String: Any]) -> [String: AIUsage] {
        let snapshot = data["accountingSnapshot"] as? [String: Any]
        let modelMetrics = (snapshot?["modelMetrics"] ?? data["modelMetrics"]) as? [String: [String: Any]]
        if let modelMetrics, !modelMetrics.isEmpty {
            return modelMetrics.compactMapValues { metric in
                guard let counts = metric["usage"] as? [String: Any] else { return nil }
                return camelCaseUsage(counts, inputIncludesCache: true)
            }
        }
        let providerMetrics = (snapshot?["providerModelMetrics"] ?? data["providerModelMetrics"]) as? [[String: Any]] ?? []
        var totals: [String: AIUsage] = [:]
        for row in providerMetrics {
            guard let metric = row["metrics"] as? [String: Any], let counts = metric["usage"] as? [String: Any],
                  let usage = camelCaseUsage(counts, inputIncludesCache: true) else { continue }
            let model = row["modelId"] as? String ?? "Unknown"
            totals[model] = totals[model, default: AIUsage()] + usage
        }
        return totals
    }

    private static func camelCaseUsage(_ fields: [String: Any], inputIncludesCache: Bool) -> AIUsage? {
        let input = AIAgentLogNumber.count(fields["inputTokens"])
        var read = AIAgentLogNumber.count(fields["cacheReadTokens"])
        var write = AIAgentLogNumber.count(fields["cacheWriteTokens"])
        let output = AIAgentLogNumber.count(fields["outputTokens"])
        if inputIncludesCache, fields["inputTokens"] != nil {
            read = min(input, read)
            write = min(input - read, write)
        }
        let usage = AIUsage(input: inputIncludesCache ? max(0, input - read - write) : input,
                            output: output, cacheRead: read, cacheWrite: write)
        return usage.total > 0 ? usage : nil
    }
}

enum AIAgentLogNumber {
    static func number(_ value: Any?) -> NSNumber? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite else { return nil }
        return number
    }

    static func count(_ value: Any?) -> Int {
        guard let count = number(value)?.doubleValue, count >= 0, count <= 1_000_000_000_000,
              let integral = Int(exactly: count) else { return 0 }
        return integral
    }
}
