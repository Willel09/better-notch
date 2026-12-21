import AppKit
import SwiftUI
import IOKit

// MARK: - Keys (shared between the controller and its settings view)

private enum XKey {
    static let statusBar = prefKey("system", "x.statusBar")
    static let showCPU = prefKey("system", "x.sbCPU")
    static let showMem = prefKey("system", "x.sbMem")
    static let showNet = prefKey("system", "x.sbNet")
    static let showGPU = prefKey("system", "x.sbGPU")
    static let diskAlert = prefKey("system", "x.diskAlert")
    static let diskPercent = prefKey("system", "x.diskPercent")
    static let memAlert = prefKey("system", "x.memAlert")
    static let thermalAlert = prefKey("system", "x.thermalAlert")
    static let sensors = prefKey("system", "x.sensors")
}

private func xBool(_ k: String, _ d: Bool = false) -> Bool {
    UserDefaults.standard.object(forKey: k) == nil ? d : UserDefaults.standard.bool(forKey: k)
}

// MARK: - Snapshot

struct SystemExtrasSnapshot {
    var gpuLoad: Double?                 // 0...100
    var localIP: String?
    var sessionDown: UInt64 = 0
    var sessionUp: UInt64 = 0
    var downRate: Double = 0             // bytes/s
    var upRate: Double = 0
    var diskFreePercent: Double?
    var memoryPressure: Int = 1          // 1 normal, 2 warning, 4 critical
    var thermal: ProcessInfo.ThermalState = .nominal
    var fans: [Int] = []                 // RPM
    var temps: [(String, Double)] = []   // label, °C
}

struct SpeedTestResult {
    var down: Double, up: Double          // bits per second
    var responsiveness: Int?
}

// MARK: - Readers (all non-blocking, read-only)

private enum XReader {
    static func gpuLoad() -> Double? {
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &it) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(it) }
        var best: Double?
        while case let s = IOIteratorNext(it), s != 0 {
            defer { IOObjectRelease(s) }
            guard let raw = IORegistryEntryCreateCFProperty(s, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue(),
                  let d = raw as? [String: Any] else { continue }
            let v = (d["Device Utilization %"] ?? d["GPU Activity(%)"]) as? NSNumber
            if let v { best = max(best ?? 0, v.doubleValue) }
        }
        return best
    }

    static func localIP() -> String? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(head) }
        var fallback: String?
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let i = p.pointee
            guard let a = i.ifa_addr, a.pointee.sa_family == UInt8(AF_INET),
                  i.ifa_flags & UInt32(IFF_UP) != 0, i.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(a, socklen_t(a.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host), name = String(cString: i.ifa_name)
            if name.hasPrefix("en") { return ip }
            if fallback == nil && !name.hasPrefix("utun") { fallback = ip }
        }
        return fallback
    }

    /// Total bytes in/out on physical interfaces since boot (wraps at 32 bit per interface; handled by caller).
    static func netBytes() -> (UInt64, UInt64) {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return (0, 0) }
        defer { freeifaddrs(head) }
        var rx: UInt64 = 0, tx: UInt64 = 0
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let i = p.pointee
            guard let a = i.ifa_addr, a.pointee.sa_family == UInt8(AF_LINK),
                  i.ifa_flags & UInt32(IFF_LOOPBACK) == 0, let data = i.ifa_data else { continue }
            let name = String(cString: i.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("pdp_ip") else { continue }
            let d = data.assumingMemoryBound(to: if_data.self).pointee
            rx += UInt64(d.ifi_ibytes); tx += UInt64(d.ifi_obytes)
        }
        return (rx, tx)
    }

    static func diskFreePercent() -> Double? {
        guard let v = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey]),
              let total = v.volumeTotalCapacity, total > 0,
              let free = v.volumeAvailableCapacityForImportantUsage else { return nil }
        return Double(free) / Double(total) * 100
    }

    static func memoryPressure() -> Int {
        var level: Int32 = 1
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else { return 1 }
        return Int(level)
    }
}

// MARK: - SMC (read-only: fan speed and temperatures where the machine exposes them)

private final class XSMC: @unchecked Sendable {
    private struct Version { var major: UInt8 = 0, minor: UInt8 = 0, build: UInt8 = 0, reserved: UInt8 = 0; var release: UInt16 = 0 }
    private struct PLimit { var version: UInt16 = 0, length: UInt16 = 0; var cpu: UInt32 = 0, gpu: UInt32 = 0, mem: UInt32 = 0 }
    private struct KeyInfo { var size: UInt32 = 0, type: UInt32 = 0; var attributes: UInt8 = 0 }
    private struct Bytes32 {
        var b: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8)
            = (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0)
    }
    private struct Param {
        var key: UInt32 = 0
        var vers = Version()
        var pLimit = PLimit()
        var info = KeyInfo()
        var result: UInt8 = 0, status: UInt8 = 0, data8: UInt8 = 0
        var data32: UInt32 = 0
        var bytes = Bytes32()
    }

    private var conn: io_connect_t = 0

    init?() {
        guard MemoryLayout<Param>.size == 80 else { return nil }   // unexpected ABI layout: refuse rather than guess
        let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard svc != 0 else { return nil }
        defer { IOObjectRelease(svc) }
        guard IOServiceOpen(svc, mach_task_self_, 0, &conn) == KERN_SUCCESS else { return nil }
    }
    deinit { if conn != 0 { IOServiceClose(conn) } }

    private func code(_ s: String) -> UInt32 { s.utf8.reduce(0) { $0 << 8 | UInt32($1) } }

    private func call(_ input: inout Param) -> Param? {
        var out = Param()
        var outSize = MemoryLayout<Param>.size
        let r = IOConnectCallStructMethod(conn, 2, &input, MemoryLayout<Param>.size, &out, &outSize)
        return r == KERN_SUCCESS && out.result == 0 ? out : nil
    }

    /// Returns the numeric value of a key (supports flt, sp78, ui8, ui16).
    func value(_ key: String) -> Double? {
        var p = Param(); p.key = code(key); p.data8 = 9      // read key info
        guard let info = call(&p) else { return nil }
        var q = Param(); q.key = code(key); q.info.size = info.info.size; q.data8 = 5  // read bytes
        guard let o = call(&q) else { return nil }
        let t = info.info.type, size = Int(info.info.size)
        let bytes = withUnsafeBytes(of: o.bytes.b) { Array($0.prefix(size)) }
        switch t {
        case code("flt "): guard bytes.count == 4 else { return nil }
            return Double(bytes.withUnsafeBytes { $0.loadUnaligned(as: Float.self) })
        case code("sp78"): guard bytes.count >= 2 else { return nil }
            return Double(Int16(bitPattern: UInt16(bytes[0]) << 8 | UInt16(bytes[1]))) / 256
        case code("ui8 "): return bytes.first.map(Double.init)
        case code("ui16"): guard bytes.count >= 2 else { return nil }
            return Double(UInt16(bytes[0]) << 8 | UInt16(bytes[1]))
        default: return nil
        }
    }

    func fans() -> [Int] {
        guard let n = value("FNum"), n > 0 else { return [] }
        return (0..<Int(min(n, 6))).compactMap { value("F\($0)Ac").map { Int($0) } }
    }

    func temps() -> [(String, Double)] {
        let keys: [(String, String)] = [("CPU", "TC0P"), ("CPU die", "TC0D"), ("GPU", "TG0P"), ("Memory", "Tm0P"), ("SSD", "TH0P"),
                                        ("CPU P-core", "Tp09"), ("CPU E-core", "Te05"), ("GPU", "Tg05")]
        var seen = Set<String>()
        return keys.compactMap { name, k in
            guard !seen.contains(name), let v = value(k), v > 1, v < 130 else { return nil }
            seen.insert(name); return (name, v)
        }
    }
}

// MARK: - Controller

@MainActor
final class SystemExtras: ObservableObject {
    static let shared = SystemExtras()

    @Published private(set) var snapshot = SystemExtrasSnapshot()
    @Published private(set) var speedTestRunning = false
    @Published private(set) var speedTest: SpeedTestResult?
    @Published private(set) var speedTestError: String?

    private var timer: Timer?
    private var running = false
    private var settingsViews = 0
    private var generation = 0
    private var item: NSStatusItem?
    private var smc: XSMC?
    private var triedSMC = false
    private var baseline: (UInt64, UInt64)?
    private var last: (UInt64, UInt64, TimeInterval)?
    private var diskAlerted = false, memAlerted = false, thermalAlerted = false
    private var thermalObserver: NSObjectProtocol?
    private var speedProcess: Process?
    private var speedTask: Task<Void, Never>?
    private var busy = false
    private var cpu: Double?

    private init() {}

    // MARK: lifecycle

    func start() {
        guard !running else { return }
        running = true
        thermalObserver = NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.running, self.settingsViews > 0 || xBool(XKey.thermalAlert) else { return }
                self.snapshot.thermal = ProcessInfo.processInfo.thermalState
                self.checkAlerts(self.snapshot)
            }
        }
        refreshNow()
    }

    func stop() {
        running = false
        generation += 1
        busy = false
        timer?.invalidate(); timer = nil
        if let o = thermalObserver { NotificationCenter.default.removeObserver(o); thermalObserver = nil }
        cancelSpeedTest(); speedProcess = nil; speedTask = nil
        speedTestRunning = false
        if let item { NSStatusBar.system.removeStatusItem(item) }
        item = nil; smc = nil; triedSMC = false; last = nil; baseline = nil; cpu = nil
        diskAlerted = false; memAlerted = false; thermalAlerted = false
        for id in ["extras.disk", "extras.mem", "extras.thermal"] { LiveActivityCenter.shared.remove(id) }
    }

    // MARK: sampling

    private func tick() {
        guard running, !busy else { return }
        let visible = settingsViews > 0
        let menu = xBool(XKey.statusBar)
        let wantSensors = visible && xBool(XKey.sensors)
        let wantGPU = visible || (menu && xBool(XKey.showGPU))
        let wantNet = visible || (menu && xBool(XKey.showNet))
        let wantDisk = visible || xBool(XKey.diskAlert)
        let wantPressure = visible || xBool(XKey.memAlert) || (menu && xBool(XKey.showMem))
        guard wantGPU || wantNet || wantDisk || wantPressure || wantSensors else { return }
        if !wantNet { last = nil }
        if !wantSensors { smc = nil; triedSMC = false }
        let openSensor = wantSensors && !triedSMC
        if wantSensors { triedSMC = true }
        let sensor = smc
        let generation = self.generation
        busy = true
        Task.detached(priority: .utility) { [weak self] in
            let smc = openSensor ? XSMC() : sensor
            let gpu = wantGPU ? XReader.gpuLoad() : nil
            let ip = visible ? XReader.localIP() : nil
            let net = wantNet ? XReader.netBytes() : nil
            let disk = wantDisk ? XReader.diskFreePercent() : nil
            let pressure = wantPressure ? XReader.memoryPressure() : 1
            let fans = smc?.fans() ?? []
            let temps = smc?.temps() ?? []
            await MainActor.run { [weak self] in
                guard let self, self.generation == generation else { return }
                self.busy = false
                guard self.running, self.timer != nil else { return }
                self.smc = smc
                self.apply(gpu: gpu, ip: ip, net: net, disk: disk, pressure: pressure, fans: fans, temps: temps)
            }
        }
    }

    private func apply(gpu: Double?, ip: String?, net: (UInt64, UInt64)?, disk: Double?, pressure: Int, fans: [Int], temps: [(String, Double)]) {
        var s = SystemExtrasSnapshot()
        s.gpuLoad = gpu; s.localIP = ip; s.diskFreePercent = disk
        s.memoryPressure = pressure; s.thermal = ProcessInfo.processInfo.thermalState
        s.fans = fans; s.temps = temps
        if let net {
            let base = baseline ?? net
            s.sessionDown = net.0 >= base.0 ? net.0 - base.0 : 0
            s.sessionUp = net.1 >= base.1 ? net.1 - base.1 : 0
            let now = ProcessInfo.processInfo.systemUptime
            if let l = last {
                let dt = now - l.2
                if dt > 0.2, net.0 >= l.0, net.1 >= l.1 {
                    s.downRate = Double(net.0 - l.0) / dt
                    s.upRate = Double(net.1 - l.1) / dt
                }
            }
            last = (net.0, net.1, now)
        }
        snapshot = s
        updateStatusItem(s)
        checkAlerts(s)
    }

    // MARK: status bar (opt-in)

    private func updateStatusItem(_ s: SystemExtrasSnapshot) {
        guard xBool(XKey.statusBar) else {
            if let item { NSStatusBar.system.removeStatusItem(item); self.item = nil }
            return
        }
        if item == nil {
            item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            item?.button?.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            item?.button?.toolTip = "Better Notch system readings"
        }
        var parts: [String] = []
        if xBool(XKey.showCPU, true), let cpu { parts.append("CPU \(Int(cpu * 100))%") }
        if xBool(XKey.showGPU), let g = s.gpuLoad { parts.append("GPU \(Int(g))%") }
        if xBool(XKey.showMem), s.memoryPressure > 1 { parts.append(s.memoryPressure >= 4 ? "MEM !!" : "MEM !") }
        if xBool(XKey.showNet) { parts.append("↓\(Self.rate(s.downRate)) ↑\(Self.rate(s.upRate))") }
        let title = parts.isEmpty ? "—" : parts.joined(separator: "  ")
        if item?.button?.title != title { item?.button?.title = title }
    }

    func updateSystemSample(cpu value: Double?, networkBaseline: (UInt64, UInt64)?) {
        baseline = networkBaseline
        cpu = value
        if item != nil, xBool(XKey.showCPU, true) { updateStatusItem(snapshot) }
    }

    // MARK: alerts

    private func checkAlerts(_ s: SystemExtrasSnapshot) {
        if xBool(XKey.diskAlert), let free = s.diskFreePercent {
            let threshold = UserDefaults.standard.object(forKey: XKey.diskPercent) == nil ? 10 : UserDefaults.standard.double(forKey: XKey.diskPercent)
            if free < threshold && !diskAlerted {
                diskAlerted = true
                flash("extras.disk", "internaldrive", "Disk low", String(format: "%.0f%% free", free), color: .orange)
            } else if free >= threshold + 2 { diskAlerted = false }
        }
        if xBool(XKey.memAlert) {
            if s.memoryPressure >= 2 && !memAlerted {
                memAlerted = true
                flash("extras.mem", "memorychip", "Memory pressure", s.memoryPressure >= 4 ? "Critical" : "High", color: s.memoryPressure >= 4 ? .red : .orange)
            } else if s.memoryPressure < 2 { memAlerted = false }
        }
        if xBool(XKey.thermalAlert) {
            let hot = s.thermal == .serious || s.thermal == .critical
            if hot && !thermalAlerted {
                thermalAlerted = true
                flash("extras.thermal", "thermometer.high", "Thermal", s.thermal == .critical ? "Critical" : "Serious", color: .red)
            } else if !hot { thermalAlerted = false }
        }
    }

    private func flash(_ id: String, _ symbol: String, _ label: String, _ value: String, color: Color) {
        LiveActivityCenter.shared.flash(.init(
            id: id, priority: 112,
            leading: AnyView(Image(systemName: symbol).foregroundStyle(color).accessibilityLabel(label)),
            trailing: AnyView(VStack(spacing: 0) {
                Text(value).font(.system(size: 12, weight: .semibold))
                Text(label).font(.system(size: 9))
            })
        ), seconds: 5)
    }

    // MARK: speed test (explicit click only)

    func runSpeedTest() {
        guard running, !speedTestRunning else { return }
        let path = "/usr/bin/networkQuality"
        guard FileManager.default.isExecutableFile(atPath: path) else {
            speedTestError = "networkQuality needs macOS 12 or later."; return
        }
        speedTestRunning = true; speedTestError = nil
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = ["-c"]
        let pipe = Pipe()
        proc.standardOutput = pipe; proc.standardError = FileHandle.nullDevice
        speedProcess = proc
        speedTask = Task.detached { [weak self] in
            var result: SpeedTestResult?
            var err: String?
            do {
                try Task.checkCancellation()
                try proc.run()
                if Task.isCancelled && proc.isRunning { proc.terminate() }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                if let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                   let d = (j["dl_throughput"] as? NSNumber)?.doubleValue, let u = (j["ul_throughput"] as? NSNumber)?.doubleValue {
                    result = SpeedTestResult(down: d, up: u, responsiveness: (j["responsiveness"] as? NSNumber)?.intValue)
                } else { err = "Speed test failed. Check your connection." }
            } catch {
                err = "Could not start speed test."
            }
            if Task.isCancelled { result = nil; err = nil }
            await MainActor.run { [weak self, result, err] in
                guard let self, self.speedProcess === proc else { return }
                self.speedProcess = nil; self.speedTask = nil; self.speedTestRunning = false
                if let result { self.speedTest = result }
                self.speedTestError = err
            }
        }
    }

    func cancelSpeedTest() {
        speedTask?.cancel()
        if let speedProcess, speedProcess.isRunning { speedProcess.terminate() }
    }

    // MARK: integration surface

    func settingsView() -> AnyView { AnyView(SystemExtrasSettings(extras: self)) }

    func quickActions() -> [QuickAction] {
        [
            QuickAction(id: "system.extras.speedtest", title: "Run Network Speed Test", symbol: "speedometer",
                        keywords: ["speed", "network", "bandwidth", "networkquality"]) { [weak self] in
                self?.runSpeedTest()
            },
            QuickAction(id: "system.extras.statusbar", title: "Status Bar Readings", symbol: "gauge.with.dots.needle.33percent",
                        keywords: ["menu bar", "cpu", "gpu", "network"],
                        isOn: { xBool(XKey.statusBar) }) {
                UserDefaults.standard.set(!xBool(XKey.statusBar), forKey: XKey.statusBar)
                Task { @MainActor in SystemExtras.shared.refreshNow() }
            }
        ]
    }

    func setSettingsVisible(_ visible: Bool) {
        settingsViews = max(0, settingsViews + (visible ? 1 : -1))
        refreshNow()
    }

    func refreshNow() {
        guard running else { return }
        let menu = xBool(XKey.statusBar)
        let wantSampling = settingsViews > 0 || xBool(XKey.diskAlert) || xBool(XKey.memAlert) ||
            (menu && (xBool(XKey.showGPU) || xBool(XKey.showNet) || xBool(XKey.showMem)))
        if wantSampling {
            if timer == nil {
                let t = Timer(timeInterval: 3, repeats: true) { [weak self] _ in Task { @MainActor in self?.tick() } }
                t.tolerance = 0.3
                RunLoop.main.add(t, forMode: .common)
                timer = t
            }
            tick()
        } else {
            timer?.invalidate()
            timer = nil
            last = nil
            smc = nil
            triedSMC = false
            generation += 1
            busy = false
        }
        updateStatusItem(snapshot)
        if xBool(XKey.thermalAlert) {
            snapshot.thermal = ProcessInfo.processInfo.thermalState
            checkAlerts(snapshot)
        }
    }

    // MARK: formatting

    nonisolated static func rate(_ bytesPerSecond: Double) -> String {
        let b = max(0, bytesPerSecond)
        if b >= 1_048_576 { return String(format: "%.1fM", b / 1_048_576) }
        if b >= 1024 { return String(format: "%.0fK", b / 1024) }
        return String(format: "%.0fB", b)
    }

    nonisolated static func size(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .binary)
    }
}

// MARK: - Settings

private struct SystemExtrasSettings: View {
    @ObservedObject var extras: SystemExtras
    @AppStorage(XKey.statusBar) private var statusBar = false
    @AppStorage(XKey.showCPU) private var showCPU = true
    @AppStorage(XKey.showGPU) private var showGPU = false
    @AppStorage(XKey.showMem) private var showMem = false
    @AppStorage(XKey.showNet) private var showNet = false
    @AppStorage(XKey.diskAlert) private var diskAlert = false
    @AppStorage(XKey.diskPercent) private var diskPercent = 10.0
    @AppStorage(XKey.memAlert) private var memAlert = false
    @AppStorage(XKey.thermalAlert) private var thermalAlert = false
    @AppStorage(XKey.sensors) private var sensors = false

    var body: some View {
        let s = extras.snapshot
        Section("Menu bar readings") {
            Toggle("Show live readings in the menu bar", isOn: $statusBar)
            if statusBar {
                Toggle("CPU", isOn: $showCPU)
                Toggle("GPU", isOn: $showGPU)
                Toggle("Memory pressure (only when elevated)", isOn: $showMem)
                Toggle("Network speed", isOn: $showNet)
            }
        }
        .onChange(of: [statusBar, showCPU, showGPU, showMem, showNet, diskAlert, memAlert, thermalAlert, sensors]) {
            extras.refreshNow()
        }
        Section("Now") {
            row("GPU load", s.gpuLoad.map { String(format: "%.0f%%", $0) } ?? "Not available")
            row("Local IP", s.localIP ?? "Offline")
            row("Network", "↓ \(SystemExtras.rate(s.downRate))/s   ↑ \(SystemExtras.rate(s.upRate))/s")
            row("Session total", "↓ \(SystemExtras.size(s.sessionDown))   ↑ \(SystemExtras.size(s.sessionUp))")
            row("Thermal state", thermalText(s.thermal))
            row("Memory pressure", s.memoryPressure >= 4 ? "Critical" : s.memoryPressure >= 2 ? "Warning" : "Normal")
            row("Disk free", s.diskFreePercent.map { String(format: "%.0f%%", $0) } ?? "—")
        }
        Section("Sensors") {
            Toggle("Read fan speed and temperatures (read-only)", isOn: $sensors)
            if sensors {
                if s.fans.isEmpty && s.temps.isEmpty {
                    Text("No readable sensors on this Mac.").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(Array(s.fans.enumerated()), id: \.offset) { i, rpm in row("Fan \(i + 1)", "\(rpm) rpm") }
                ForEach(Array(s.temps.enumerated()), id: \.offset) { _, t in row(t.0, String(format: "%.0f °C", t.1)) }
            }
        }
        Section("Alerts") {
            Toggle("Low disk space", isOn: $diskAlert)
            if diskAlert { Stepper("Alert below \(Int(diskPercent))% free", value: $diskPercent, in: 3...30, step: 1) }
            Toggle("Memory pressure", isOn: $memAlert)
            Toggle("Serious or critical thermal state", isOn: $thermalAlert)
        }
        Section("Network speed test") {
            HStack {
                Button(extras.speedTestRunning ? "Testing…" : "Run Speed Test") { extras.runSpeedTest() }
                    .disabled(extras.speedTestRunning)
                if extras.speedTestRunning { Button("Cancel") { extras.cancelSpeedTest() } }
            }
            if let r = extras.speedTest {
                row("Download", String(format: "%.0f Mbps", r.down / 1_000_000))
                row("Upload", String(format: "%.0f Mbps", r.up / 1_000_000))
                if let rpm = r.responsiveness { row("Responsiveness", "\(rpm) RPM") }
            }
            if let e = extras.speedTestError { Text(e).font(.caption).foregroundStyle(.red) }
            Text("Runs only when you click. It uses Apple's networkQuality tool and transfers data for about 15 seconds.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func row(_ name: String, _ value: String) -> some View {
        HStack { Text(name); Spacer(); Text(value).foregroundStyle(.secondary).monospacedDigit() }
    }

    private func thermalText(_ t: ProcessInfo.ThermalState) -> String {
        switch t {
        case .nominal: return "Nominal"
        case .fair: return "Fair"
        case .serious: return "Serious"
        case .critical: return "Critical"
        @unknown default: return "Unknown"
        }
    }
}
