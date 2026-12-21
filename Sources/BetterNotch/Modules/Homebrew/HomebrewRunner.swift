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
    }

    struct Output {
        let status: Int32
        let text: String
    }

    struct Job {
        let label: String
        let steps: [Step]
        let onLine: @MainActor (String) -> Void
        let onDone: @MainActor ([Output]) -> Void
    }

    private let lock = NSLock()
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
        if let running, running.isRunning { running.terminate() }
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
        DispatchQueue.global(qos: .utility).async { [self] in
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
            guard let path = BrewCLI.path else {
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
        process.standardOutput = pipe
        process.standardError = pipe
        lock.lock()
        guard !cancelled else {
            lock.unlock()
            return Output(status: -2, text: "Cancelled")
        }
        do {
            try process.run()
        } catch {
            lock.unlock()
            return Output(status: -1, text: error.localizedDescription)
        }
        self.process = process
        lock.unlock()

        let handle = pipe.fileHandleForReading
        var data = Data()
        while true {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            data.append(chunk)
            if step.echo, let line = BrewParse.lastLine(String(decoding: chunk, as: UTF8.self)) {
                onLine(line)
            }
        }
        process.waitUntilExit()

        lock.lock()
        self.process = nil
        lock.unlock()
        return Output(status: process.terminationStatus, text: String(decoding: data, as: UTF8.self))
    }

    private func post(_ block: @escaping @MainActor () -> Void) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated { block() }
        }
    }
}

/// Parsers for brew's text and JSON output. Pure functions, safe to call off the main actor.
enum BrewParse {
    static func lastLine(_ text: String) -> String? {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last(where: { !$0.isEmpty })
    }

    static func names(_ output: String) -> [String] {
        output.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private static func object(_ text: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
    }

    private static func dictionaries(_ value: Any?) -> [[String: Any]] {
        value as? [[String: Any]] ?? []
    }

    /// Names from `brew list --formula` / `--cask`, enriched with versions and descriptions from `brew info --json=v2 --installed`.
    static func installed(formulaNames: [String], caskNames: [String], infoJSON: String) -> [BrewPackage] {
        var formulaInfo: [String: (version: String?, desc: String?)] = [:]
        var caskInfo: [String: (version: String?, desc: String?)] = [:]
        if let root = object(infoJSON) {
            for formula in dictionaries(root["formulae"]) {
                guard let name = formula["name"] as? String else { continue }
                let version = (formula["installed"] as? [[String: Any]])?.compactMap { $0["version"] as? String }.last
                formulaInfo[name] = (version, formula["desc"] as? String)
            }
            for cask in dictionaries(root["casks"]) {
                guard let token = cask["token"] as? String else { continue }
                caskInfo[token] = (cask["installed"] as? String, cask["desc"] as? String)
            }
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
    static func outdated(_ json: String) -> [BrewPackage] {
        guard let root = object(json) else { return [] }
        var list: [BrewPackage] = []
        for formula in dictionaries(root["formulae"]) {
            guard let name = formula["name"] as? String else { continue }
            let installed = (formula["installed_versions"] as? [String])?.joined(separator: ", ")
            list.append(BrewPackage(kind: .formula, name: name, installedVersion: installed,
                                    latestVersion: formula["current_version"] as? String, desc: nil))
        }
        for cask in dictionaries(root["casks"]) {
            guard let name = (cask["token"] as? String) ?? (cask["name"] as? String) else { continue }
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
        for raw in output.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("==>") {
                let header = line.lowercased()
                kind = header.contains("cask") ? .cask : (header.contains("formula") ? .formula : nil)
                continue
            }
            guard let kind, !line.isEmpty else { continue }
            // Accept plain names only; skip sentences such as "If you meant …" and error lines.
            let tokens = line.split(separator: " ")
            guard let name = tokens.first,
                  tokens.count == 1 || tokens.dropFirst().allSatisfy({ $0 == "✔" }) else { continue }
            let package = BrewPackage(kind: kind, name: String(name), installedVersion: nil, latestVersion: nil, desc: nil)
            if kind == .cask {
                if casks.count < limitPerKind { casks.append(package) }
            } else if formulas.count < limitPerKind {
                formulas.append(package)
            }
        }
        return formulas + casks
    }
}
