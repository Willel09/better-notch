import AppKit
import Foundation

/// Locates the Homebrew executable and builds the environment brew runs in.
enum BrewCLI {
    static var path: String? {
        ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["HOMEBREW_NO_AUTO_UPDATE"] = "1"
        env["HOMEBREW_NO_ENV_HINTS"] = "1"
        env["HOMEBREW_NO_INSTALL_CLEANUP"] = "1"
        env["HOMEBREW_NO_INSTALL_UPGRADE"] = "1"
        env["HOMEBREW_NO_AUTOREMOVE"] = "1"
        env["HOMEBREW_NO_INSECURE_REDIRECT"] = "1"
        env["HOMEBREW_NO_COLOR"] = "1"
        // An app launched from Finder has a minimal PATH; brew needs git and friends on it.
        env["PATH"] = "/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"
        return env
    }
}

struct BrewPackage: Identifiable, Hashable {
    enum Kind: String, Hashable {
        case formula, cask
    }

    let kind: Kind
    let name: String
    var installedVersion: String?
    /// Set for outdated packages: the version Homebrew would install.
    var latestVersion: String?
    var desc: String?

    var id: String { kind.rawValue + ":" + name }
}

/// Runs brew commands one job at a time on a background queue. Output lines and the
/// final result are delivered on the main actor.
final class BrewRunner: @unchecked Sendable {
    struct Step {
        let args: [String]
        /// When true, the last line of output is streamed to `onLine`.
        var echo = false
        var executable: String? = nil
    }

    struct Output {
        let status: Int32
        let text: String
        var standardError = ""
        var failureDetail: String? { BrewParse.lastLine(standardError) ?? BrewParse.lastLine(text) }
    }

    struct Job {
        let label: String
        let steps: [Step]
        let onLine: @MainActor (String) -> Void
        let onDone: @MainActor ([Output]) -> Void
    }

    private let lock = NSLock()
    // Both module surfaces use Homebrew; serialize their jobs.
    private static let jobs = DispatchQueue(label: "betternotch.homebrew.jobs", qos: .utility)
    private var pending: [Job] = []
    private var active = false
    private var cancelled = false
    private var process: Process?

    func enqueue(_ job: Job) {
        lock.lock()
        pending.append(job)
        lock.unlock()
        pump()
    }

    static func read(executable: String? = nil, args: [String]) async -> Output {
        let reader = BrewRunner()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                reader.enqueue(Job(label: "", steps: [Step(args: args, executable: executable)],
                                   onLine: { _ in },
                                   onDone: { continuation.resume(returning: $0.first ?? Output(status: -1, text: "")) }),
                               cancelled: Task.isCancelled)
            }
        } onCancel: {
            reader.cancelAll()
        }
    }

    private func enqueue(_ job: Job, cancelled: Bool) {
        lock.lock()
        if cancelled || self.cancelled {
            lock.unlock()
            post { job.onDone([Output(status: -2, text: "Cancelled")]) }
        } else {
            pending.append(job)
            lock.unlock()
            pump()
        }
    }

    /// Drops queued jobs (their `onDone` gets status -2) and stops the running one.
    func cancelAll() {
        lock.lock()
        let dropped = pending
        pending.removeAll()
        cancelled = true
        let running = process
        lock.unlock()
        post {
            for job in dropped { job.onDone([Output(status: -2, text: "Cancelled")]) }
        }
        if let running {
            DispatchQueue.global(qos: .utility).async { if running.isRunning { running.terminate() } }
        }
    }

    private func pump() {
        lock.lock()
        guard !active, !pending.isEmpty else {
            lock.unlock()
            return
        }
        active = true
        cancelled = false
        let job = pending.removeFirst()
        lock.unlock()
        Self.jobs.async { [self] in
            execute(job)
        }
    }

    private func execute(_ job: Job) {
        post { job.onLine(job.label) }
        var outputs: [Output] = []
        for step in job.steps {
            guard !lock.withLock({ cancelled }) else {
                outputs.append(Output(status: -2, text: "Cancelled"))
                break
            }
            guard let path = step.executable ?? BrewCLI.path else {
                outputs.append(Output(status: -1, text: "Homebrew is not installed"))
                break
            }
            let result = run(path, step) { line in
                self.post { job.onLine(line) }
            }
            outputs.append(result)
            if result.status != 0 { break }
        }
        lock.lock()
        active = false
        lock.unlock()
        post { job.onDone(outputs) }
        pump()
    }

    private func run(_ path: String, _ step: Step, onLine: (String) -> Void) -> Output {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = step.args
        process.environment = BrewCLI.environment
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        let errors = Pipe()
        process.standardOutput = pipe
        process.standardError = errors
        guard !lock.withLock({ cancelled }) else {
            return Output(status: -2, text: "Cancelled")
        }
        do {
            try process.run()
        } catch {
            return Output(status: -1, text: error.localizedDescription)
        }
        let cancelledAtLaunch = lock.withLock {
            self.process = process
            return cancelled
        }
        if cancelledAtLaunch, process.isRunning { process.terminate() }

        // Keep warnings separate from JSON and drain both pipes before waiting for brew.
        let stderr = BrewErrorCapture()
        DispatchQueue.global(qos: .utility).async {
            let handle = errors.fileHandleForReading
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                stderr.tail = Data((stderr.tail + chunk).suffix(32 << 10))
            }
            stderr.finished.signal()
        }
        let handle = pipe.fileHandleForReading
        let maxOutput = step.echo ? 64 << 10 : 24 << 20
        var data = Data()
        var exceededLimit = false
        var lastUpdate = -Double.infinity
        while true {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            if step.echo {
                data = Data((data + chunk).suffix(maxOutput))
                let now = ProcessInfo.processInfo.systemUptime
                if now - lastUpdate >= 0.2, let line = BrewParse.lastLine(String(decoding: chunk, as: UTF8.self)) {
                    lastUpdate = now
                    onLine(String(line.prefix(500)))
                }
            } else if data.count + chunk.count <= maxOutput, !exceededLimit {
                data.append(chunk)
            } else {
                exceededLimit = true
            }
        }
        stderr.finished.wait()
        process.waitUntilExit()

        lock.lock()
        self.process = nil
        lock.unlock()
        if exceededLimit { return Output(status: -1, text: "Homebrew returned too much output.") }
        return Output(status: process.terminationStatus, text: String(decoding: data, as: UTF8.self),
                      standardError: String(decoding: stderr.tail, as: UTF8.self))
    }

    private func post(_ block: @escaping @MainActor () -> Void) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated { block() }
        }
    }
}

private final class BrewErrorCapture: @unchecked Sendable {
    let finished = DispatchSemaphore(value: 0)
    var tail = Data()
}

/// Parsers for brew's text and JSON output. Pure functions, safe to call off the main actor.
enum BrewParse {
    static func isPackageName(_ name: String) -> Bool {
        let pattern = #/^(?:[A-Za-z0-9][A-Za-z0-9_.-]*\/[A-Za-z0-9][A-Za-z0-9_.-]*\/)?[A-Za-z0-9][A-Za-z0-9@+_.-]*$/#
        return name.wholeMatch(of: pattern) != nil
    }

    static func lastLine(_ text: String) -> String? {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last(where: { !$0.isEmpty })
    }

    static func names(_ output: String) -> [String] {
        Set(output.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter(isPackageName)).sorted()
    }

    private static func object(_ text: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
    }

    /// Names from `brew list --formula` / `--cask`, enriched with versions and descriptions from `brew info --json=v2 --installed`.
    static func installed(formulaNames: [String], caskNames: [String], infoJSON: String) -> [BrewPackage]? {
        guard let root = object(infoJSON), let formulae = root["formulae"] as? [[String: Any]],
              let caskEntries = root["casks"] as? [[String: Any]] else { return nil }
        var formulaInfo: [String: (version: String?, desc: String?)] = [:]
        var caskInfo: [String: (version: String?, desc: String?)] = [:]
        for formula in formulae {
            guard let name = formula["name"] as? String else { continue }
            let version = (formula["installed"] as? [[String: Any]])?.compactMap { $0["version"] as? String }.last
            formulaInfo[name] = (version, formula["desc"] as? String)
            if let full = formula["full_name"] as? String { formulaInfo[full] = formulaInfo[name] }
        }
        for cask in caskEntries {
            guard let token = cask["token"] as? String else { continue }
            caskInfo[token] = (cask["installed"] as? String, cask["desc"] as? String)
            if let full = cask["full_token"] as? String { caskInfo[full] = caskInfo[token] }
        }
        let formulas = formulaNames.map { name in
            BrewPackage(kind: .formula, name: name, installedVersion: formulaInfo[name]?.version,
                        latestVersion: nil, desc: formulaInfo[name]?.desc)
        }
        let casks = caskNames.map { name in
            BrewPackage(kind: .cask, name: name, installedVersion: caskInfo[name]?.version,
                        latestVersion: nil, desc: caskInfo[name]?.desc)
        }
        return (formulas + casks).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// From `brew outdated --json=v2`.
    static func outdated(_ json: String) -> [BrewPackage]? {
        guard let root = object(json), let formulae = root["formulae"] as? [[String: Any]],
              let casks = root["casks"] as? [[String: Any]] else { return nil }
        var list: [BrewPackage] = []
        var seen = Set<String>()
        for formula in formulae {
            guard let name = formula["name"] as? String, isPackageName(name),
                  seen.insert("formula:" + name).inserted else { continue }
            let installed = (formula["installed_versions"] as? [String])?.joined(separator: ", ")
            list.append(BrewPackage(kind: .formula, name: name, installedVersion: installed,
                                    latestVersion: formula["current_version"] as? String, desc: nil))
        }
        for cask in casks {
            guard let name = (cask["token"] as? String) ?? (cask["name"] as? String),
                  isPackageName(name), seen.insert("cask:" + name).inserted else { continue }
            let installed = (cask["installed_versions"] as? String)
                ?? (cask["installed_versions"] as? [String])?.joined(separator: ", ")
            list.append(BrewPackage(kind: .cask, name: name, installedVersion: installed,
                                    latestVersion: cask["current_version"] as? String, desc: nil))
        }
        return list.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// From `brew search <term>`: sections "==> Formulae" and "==> Casks", one name per line.
    static func search(_ output: String, limitPerKind: Int = 60) -> [BrewPackage] {
        var kind: BrewPackage.Kind?
        var formulas: [BrewPackage] = []
        var casks: [BrewPackage] = []
        var seen = Set<String>()
        for raw in output.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("==>") {
                let header = line.lowercased()
                kind = header.contains("cask") ? .cask : (header.contains("formula") ? .formula : nil)
                continue
            }
            guard let kind, !line.isEmpty else { continue }
            // Accept plain names only; skip sentences such as "If you meant …" and error lines.
            let tokens = line.split(whereSeparator: \.isWhitespace).filter { $0 != "✔" && $0 != "✔︎" }
            guard !tokens.isEmpty, tokens.allSatisfy({ isPackageName(String($0)) }) else { continue }
            for name in tokens {
                let package = BrewPackage(kind: kind, name: String(name), installedVersion: nil, latestVersion: nil, desc: nil)
                guard seen.insert(package.id).inserted else { continue }
                if kind == .cask {
                    if casks.count < limitPerKind { casks.append(package) }
                } else if formulas.count < limitPerKind {
                    formulas.append(package)
                }
            }
        }
        return formulas + casks
    }
}
