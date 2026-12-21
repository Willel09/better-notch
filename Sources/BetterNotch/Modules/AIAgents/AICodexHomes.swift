import Foundation

struct AICodexHome: Hashable {
    let path: String
    let sessionsPath: String

    var label: String { URL(fileURLWithPath: path).lastPathComponent }

    static func discover(home: String, environment: [String: String] = ProcessInfo.processInfo.environment,
                         additionalHomes: [String] = []) -> [Self] {
        let fm = FileManager.default
        let userHome = URL(fileURLWithPath: home, isDirectory: true)
        let entries = (try? fm.contentsOfDirectory(atPath: home)) ?? []
        var paths = [userHome.appendingPathComponent(".codex").path]
        paths += [environment["CODEX_HOME"]].compactMap { $0 }
        paths += additionalHomes
        paths += entries.sorted().filter { $0.hasPrefix(".codex-") }.map { userHome.appendingPathComponent($0).path }

        var seenSessionRoots = Set<String>()
        return paths.compactMap { candidate in
            guard let url = AIAgentTranscriptSources.localURL(path: candidate, home: home)?
                .resolvingSymlinksInPath().standardizedFileURL else { return nil }
            let sessions = url.appendingPathComponent("sessions", isDirectory: true).resolvingSymlinksInPath()
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: sessions.path, isDirectory: &isDirectory), isDirectory.boolValue,
                  seenSessionRoots.insert(sessions.path).inserted else { return nil }
            return Self(path: url.path, sessionsPath: sessions.path)
        }
    }
}

// openai/codex: codex-rs/protocol/src/protocol.rs (RateLimitSnapshot, RateLimitWindow)
struct AICodexLimitObservation: Equatable {
    struct Window: Equatable {
        let usedPercent: Double
        let minutes: Int?
        let resetsAt: Date?

        fileprivate init?(_ raw: Any?) {
            guard let raw = raw as? [String: Any],
                  let percent = AIAgentLogNumber.number(raw["used_percent"])?.doubleValue, percent >= 0 else { return nil }
            usedPercent = percent
            let duration = AIAgentLogNumber.count(raw["window_minutes"])
            minutes = duration > 0 ? duration : nil
            let reset = AIAgentLogNumber.number(raw["resets_at"])?.doubleValue
            resetsAt = reset.flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
        }
    }

    let observedAt: Date
    let bucket: String
    let name: String
    let primary: Window?
    let secondary: Window?

    init?(rateLimits: Any?, observedAt: Date) {
        guard let raw = rateLimits as? [String: Any] else { return nil }
        primary = Window(raw["primary"])
        secondary = Window(raw["secondary"])
        guard primary != nil || secondary != nil else { return nil }
        self.observedAt = observedAt
        let limitID = raw["limit_id"] as? String
        bucket = limitID.flatMap { $0.isEmpty ? nil : $0 } ?? "codex"
        name = raw["limit_name"] as? String ?? bucket
    }

    func keepLatest(in observations: inout [String: Self]) {
        if let prior = observations[bucket], prior.observedAt > observedAt { return }
        observations[bucket] = self
    }

    static func summaries(_ byHome: [AICodexHome: [String: Self]], now: Date) -> [String] {
        let duplicateLabels = Set(Dictionary(grouping: byHome.keys, by: \.label)
            .filter { $0.value.count > 1 }.keys)
        return byHome.keys.sorted { $0.path < $1.path }.flatMap { home in
            (byHome[home] ?? [:]).values.sorted { $0.bucket < $1.bucket }.compactMap { sample -> String? in
                let windows = [sample.primary, sample.secondary].compactMap { $0 }.filter {
                    $0.resetsAt.map { $0 > now } ?? true
                }
                guard !windows.isEmpty else { return nil }
                let label = duplicateLabels.contains(home.label) ? home.path : home.label
                let scope = sample.bucket == "codex" ? label : "\(label) · \(sample.name)"
                let usage = windows.map { window in
                    let percent = String(format: "%.0f%%", window.usedPercent)
                    guard let minutes = window.minutes else { return percent }
                    if minutes % 1440 == 0 { return "\(minutes / 1440)d \(percent)" }
                    if minutes % 60 == 0 { return "\(minutes / 60)h \(percent)" }
                    return "\(minutes)m \(percent)"
                }.joined(separator: ", ")
                return "\(scope): \(usage) used"
            }
        }
    }
}
