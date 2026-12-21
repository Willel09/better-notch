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

    static func isRunning(_ bundleID: String) -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }
}
