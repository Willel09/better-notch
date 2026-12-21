import AppKit
import Foundation

enum Shell {
    /// Runs an executable synchronously and returns stdout (trimmed). Use off the main thread for slow tools.
    @discardableResult
    static func run(_ launchPath: String, _ args: [String] = [], env: [String: String]? = nil) -> (out: String, status: Int32) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: launchPath)
        p.arguments = args
        if let env { p.environment = ProcessInfo.processInfo.environment.merging(env) { $1 } }
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice // an undrained pipe can deadlock chatty tools
        do { try p.run() } catch { return ("", -1) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines), p.terminationStatus)
    }

    /// Runs a zsh command line.
    @discardableResult
    static func sh(_ command: String) -> (out: String, status: Int32) {
        run("/bin/zsh", ["-lc", command])
    }

    static func async(_ launchPath: String, _ args: [String] = [], completion: @escaping @MainActor (String, Int32) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let r = run(launchPath, args)
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(r.out, r.status) } }
        }
    }

    /// Handle for a cancellable background process started with `Shell.start`.
    final class Job: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var _cancelled = false
        var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return _cancelled }

        fileprivate func attach(_ p: Process) -> Bool {
            lock.lock(); defer { lock.unlock() }
            process = p
            return !_cancelled
        }

        /// Terminates the process (SIGTERM, then SIGKILL after 2 s). Completion still fires, with status 15/9.
        func cancel() {
            lock.lock()
            _cancelled = true
            let p = process
            lock.unlock()
            guard let p, p.isRunning else { return }
            p.terminate()
            let pid = p.processIdentifier
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { if p.isRunning { kill(pid, SIGKILL) } }
        }
    }

    /// Like `async`, but returns a `Job` you can `cancel()`. Completion runs on the main actor
    /// with `cancelled == true` when the job was cancelled.
    @discardableResult
    static func start(_ launchPath: String, _ args: [String] = [], env: [String: String]? = nil,
                      completion: @escaping @MainActor (_ out: String, _ status: Int32, _ cancelled: Bool) -> Void) -> Job {
        let job = Job()
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: launchPath)
            p.arguments = args
            if let env { p.environment = ProcessInfo.processInfo.environment.merging(env) { $1 } }
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            var out = "", status: Int32 = -1
            if job.attach(p), (try? p.run()) != nil {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                out = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                status = p.terminationStatus
            }
            let cancelled = job.isCancelled
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(out, status, cancelled) } }
        }
        return job
    }

    /// Cancellable zsh command line (login shell, so Homebrew etc. are on PATH).
    @discardableResult
    static func startSh(_ command: String, completion: @escaping @MainActor (_ out: String, _ status: Int32, _ cancelled: Bool) -> Void) -> Job {
        start("/bin/zsh", ["-lc", command], completion: completion)
    }
}

enum AppleScript {
    /// Runs AppleScript source and returns the string result (nil on error).
    @discardableResult
    static func run(_ source: String) -> String? {
        var err: NSDictionary?
        guard let s = NSAppleScript(source: source) else { return nil }
        let r = s.executeAndReturnError(&err)
        if err != nil { return nil }
        return r.stringValue
    }

    struct Failure: Error {
        /// AppleScript/OSA error number, e.g. -1743 (not authorized to send Apple events), -600 (app not running), -128 (user cancelled).
        let number: Int
        let message: String
        /// The user denied Automation for the target app (System Settings > Privacy > Automation).
        var isNotAuthorized: Bool { number == -1743 }
    }

    /// Runs AppleScript and returns the string result (empty when the script returns nothing), or the error number and message.
    static func runDetailed(_ source: String) -> Result<String, Failure> {
        var err: NSDictionary?
        guard let s = NSAppleScript(source: source) else { return .failure(Failure(number: -2700, message: "Could not create script")) }
        let r = s.executeAndReturnError(&err)
        if let err {
            let n = (err[NSAppleScript.errorNumber] as? NSNumber)?.intValue ?? -1
            let msg = err[NSAppleScript.errorMessage] as? String ?? "AppleScript error \(n)"
            return .failure(Failure(number: n, message: msg))
        }
        return .success(r.stringValue ?? "")
    }

    static func isRunning(_ bundleID: String) -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }
}
