import Combine
import SwiftUI

@MainActor
final class SystemMonitorModule: NotchModule, ObservableObject {
    let id = "system"
    let title = "System"
    let symbol = "cpu"
    let category = ModuleCategory.system
    let summary = "CPU, memory, disk, network and battery at a glance, with history graphs."
    let hasNotchTab = true
    var preferredHeight: CGFloat {
        let c = cards
        if c.isEmpty { return 100 }
        var cells = 0
        if c.contains(.cpu) { cells += 2 }
        if c.contains(.memory) { cells += 2 }
        if c.contains(.disk) { cells += 2 }
        if c.contains(.network) { cells += 1 }
        if c.contains(.battery) { cells += 1 }
        let rows = CGFloat((cells + 3) / 4)
        var h: CGFloat = 24 + 8 + rows * 69 + (rows - 1) * 10 + 8
        if UserDefaults.standard.bool(forKey: prefKey("system", "showCores")) && c.contains(.cpu) { h += 59 }
        else { h += 36 }
        return h + 6
    }
    private var heightWatch: AnyCancellable?

    @AppStorage(prefKey("system", "interval")) fileprivate var interval = 2.0 {
        didSet {
            objectWillChange.send()
            scheduleTimer()
        }
    }
    @AppStorage(prefKey("system", "alerts")) fileprivate var alerts = false {
        didSet {
            objectWillChange.send()
            if !alerts { resetAlerts() }
            scheduleTimer()
        }
    }
    @AppStorage(prefKey("system", "hiddenCards")) private var hiddenCards = ""
    @Published fileprivate var history: [SystemSample] = []

    private let queue = DispatchQueue(label: "BetterNotch.systemSampler", qos: .utility)
    private var sampler: SystemSampler?
    private var timer: Timer?
    private var sampleWork: DispatchWorkItem?
    private var visibleViews = 0
    private var visibleWidgets = 0
    private var highCPUSince: TimeInterval?
    private var cpuAlerted = false
    private var batteryAlerted = false

    fileprivate var sample: SystemSample { history.last ?? SystemSample() }
    fileprivate var cards: [SystemMonitorCard] {
        let hidden = Set(hiddenCards.split(separator: ",").map(String.init))
        return SystemMonitorCard.allCases.filter { !hidden.contains($0.rawValue) }
    }

    func start() {
        heightWatch = NotchHeightWatch.make(moduleID: id, height: { [weak self] in self?.preferredHeight ?? 100 },
                                            publishers: [objectWillChange.map { _ in () }.eraseToAnyPublisher()])
        guard sampler == nil else { return }
        sampler = SystemSampler()
        SystemExtras.shared.start { [weak self] in self?.scheduleTimer() }
        scheduleTimer()
    }

    func stop() {
        heightWatch = nil
        timer?.invalidate()
        timer = nil
        sampler = nil
        sampleWork?.cancel()
        sampleWork = nil
        SystemExtras.shared.stop()
        history.removeAll()
        resetAlerts()
    }

    private func scheduleTimer() {
        timer?.invalidate()
        timer = nil
        guard sampler != nil, needsSamples else { return }
        let period = max(1, interval)
        timer = Timer.scheduledTimer(withTimeInterval: period, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        timer?.tolerance = period * 0.1
        refresh()
    }

    private var needsSamples: Bool {
        alerts || visibleWidgets > 0 || (visibleViews > 0 && !cards.isEmpty) || SystemExtras.shared.needsSystemSamples
    }

    private func refresh() {
        guard let sampler, sampleWork == nil, needsSamples else { return }
        let showProcesses = false // process list is not shown in System Analytics
        let work = DispatchWorkItem { [weak self] in
            let result = autoreleasepool { sampler.sample(showProcesses: showProcesses) }
            let sessionNetwork = sampler.sessionNetwork
            DispatchQueue.main.async { [weak self] in
                guard let self, self.sampler === sampler else { return }
                self.sampleWork = nil
                guard self.needsSamples else { return }
                self.checkAlerts(result)
                var history = self.history
                if history.count == 60 { history.removeFirst() }
                history.append(result)
                self.history = history
                SystemExtras.shared.updateSystemSample(result, sessionNetwork: sessionNetwork)
            }
        }
        sampleWork = work
        queue.async(execute: work)
    }

    private func checkAlerts(_ result: SystemSample) {
        guard alerts else { return }
        if let cpu = result.cpu, cpu > 0.9 {
            if highCPUSince == nil || result.time - sample.time > 2.5 * max(1, interval) {
                highCPUSince = result.time
                cpuAlerted = false
            }
            if let since = highCPUSince, result.time - since >= 30, !cpuAlerted {
                cpuAlerted = true
                flash("system.cpu", symbol: "cpu", label: "High CPU", value: cpu.bnPercent)
            }
        } else {
            highCPUSince = nil
            cpuAlerted = false
        }
        if let battery = result.battery {
            if battery.fraction < 0.15 {
                if !batteryAlerted {
                    batteryAlerted = true
                    flash("system.battery", symbol: "battery.25percent", label: "Low battery",
                          value: battery.fraction.bnPercent)
                }
            } else {
                batteryAlerted = false
            }
        }
    }

    private func resetAlerts() {
        highCPUSince = nil
        cpuAlerted = false
        batteryAlerted = false
        LiveActivityCenter.shared.remove("system.cpu")
        LiveActivityCenter.shared.remove("system.battery")
    }

    private func flash(_ id: String, symbol: String, label: String, value: String) {
        LiveActivityCenter.shared.flash(.init(
            id: id, priority: id == "system.battery" ? 111 : 110,
            leading: AnyView(Image(systemName: symbol).foregroundStyle(Color.orange).accessibilityLabel(label)),
            trailing: AnyView(VStack(spacing: 0) {
                Text(value).font(.system(size: 12, weight: .semibold)).monospacedDigit()
                Text(label).font(.system(size: 9))
            })
        ), seconds: id == "system.cpu" ? 6 : 3)
    }

    func notchView() -> AnyView {
        AnyView(SystemMonitorView(module: self)
            .onAppear {
                self.visibleViews += 1
                self.scheduleTimer()
            }
            .onDisappear {
                self.visibleViews = max(0, self.visibleViews - 1)
                self.scheduleTimer()
            })
    }

    func widgetView() -> AnyView? {
        AnyView(SystemMonitorWidget(module: self)
            .onAppear { self.visibleWidgets += 1; self.scheduleTimer() }
            .onDisappear { self.visibleWidgets = max(0, self.visibleWidgets - 1); self.scheduleTimer() })
    }

    func settingsView() -> AnyView? { AnyView(SystemMonitorSettings(module: self)) }

    func quickActions() -> [QuickAction] { SystemExtras.shared.quickActions() }

    fileprivate func setVisible(_ visible: Bool, for card: SystemMonitorCard) {
        let current = cards
        let hidden = SystemMonitorCard.allCases.filter { $0 == card ? !visible : !current.contains($0) }
        hiddenCards = hidden.map(\.rawValue).joined(separator: ",")
        objectWillChange.send()
        scheduleTimer()
    }
}

private struct SystemMonitorSettings: View {
    @ObservedObject var module: SystemMonitorModule

    var body: some View {
        Form {
            Section("Sampling") {
                Picker("Sample interval", selection: $module.interval) {
                    ForEach([1.0, 2.0, 3.0, 5.0, 10.0], id: \.self) {
                        Text("\(Int($0)) seconds").tag($0)
                    }
                }
                Toggle("High CPU and low battery alerts", isOn: $module.alerts)
            }
            Section("Cards") {
                ForEach(SystemMonitorCard.allCases) { card in
                    Toggle(card.rawValue, isOn: Binding(get: { module.cards.contains(card) },
                                                        set: { module.setVisible($0, for: card) }))
                }
            }
            SystemExtras.shared.settingsView()
        }
        .formStyle(.grouped)
        .onAppear { SystemExtras.shared.setSettingsVisible(true) }
        .onDisappear { SystemExtras.shared.setSettingsVisible(false) }
    }
}

private enum SystemMonitorCard: String, CaseIterable, Identifiable {
    case cpu = "CPU", memory = "Memory", disk = "Disk", network = "Network", battery = "Battery"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .cpu: "cpu"
        case .memory: "memorychip"
        case .disk: "internaldrive"
        case .network: "arrow.up.arrow.down"
        case .battery: "battery.75percent"
        }
    }
}

private struct SystemMonitorSparkline: View {
    let values: [Double?]
    var tint = Theme.accent

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .bottom) {
            Rectangle().fill(Color.white.opacity(0.06)).frame(height: 0.5)
            Path { path in
                var previousPoint: CGPoint?
                for (index, value) in values.enumerated() {
                    guard let value else {
                        previousPoint = nil
                        continue
                    }
                    let point = CGPoint(x: geometry.size.width * CGFloat(60 - values.count + index) / 59,
                                        y: 1 + (geometry.size.height - 2) * (1 - min(1, max(0, value))))
                    if previousPoint != nil {
                        path.addLine(to: point)
                    } else {
                        path.move(to: CGPoint(x: max(0, point.x - 1), y: point.y))
                        path.addLine(to: point)
                    }
                    previousPoint = point
                }
            }
            .stroke(tint, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            }
        }
        .frame(minHeight: 27, maxHeight: .infinity)
        .accessibilityHidden(true)
    }
}

private struct SystemMonitorWidget: View {
    @ObservedObject var module: SystemMonitorModule
    @Environment(\.dashboardTitlesWidget) private var titled

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !titled { NotchLabel(text: "System") }
            ViewThatFits(in: .horizontal) {
                rings(size: 43, spacing: 8)
                rings(size: 30, spacing: 4)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func rings(size: CGFloat, spacing: CGFloat) -> some View {
        HStack(spacing: spacing) {
            ring("CPU", value: module.sample.cpu, size: size)
            ring("RAM", value: module.sample.memory?.fraction, size: size)
        }
    }

    private func ring(_ label: String, value: Double?, size: CGFloat) -> some View {
        let percent = value?.bnPercent ?? "—"
        return VStack(spacing: 4) {
            ZStack {
                Circle().stroke(Color.white.opacity(0.1), lineWidth: 4)
                Circle().trim(from: 0, to: value ?? 0)
                    .stroke((value ?? 0) > 0.9 ? Color.orange : Theme.accent, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Text(percent).font(.system(size: 11, weight: .semibold)).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.75)
            }
            .frame(width: size, height: size)
            Text(label).font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(value == nil ? "Unavailable" : percent)
    }
}

// MARK: - System Analytics view

private enum SystemInfoStatic {
    static func string(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        return String(cString: buffer)
    }
    static func int(_ name: String) -> Int? {
        var value = 0
        var size = MemoryLayout<Int>.size
        return sysctlbyname(name, &value, &size, nil, 0) == 0 ? value : nil
    }
    static let chip = string("machdep.cpu.brand_string") ?? "Mac"
    static let cores: String = {
        if let p = int("hw.perflevel0.logicalcpu"), let e = int("hw.perflevel1.logicalcpu") { return "\(p)P + \(e)E" }
        return "\(ProcessInfo.processInfo.processorCount)"
    }()
    static let macOS: String = {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion)"
    }()
}

private struct SystemMonitorView: View {
    @ObservedObject var module: SystemMonitorModule
    @ObservedObject private var extras = SystemExtras.shared
    @AppStorage(prefKey("system", "showCores")) private var showCores = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            NotchHeader("System Analytics", subtitle: "\(SystemInfoStatic.chip) · live monitoring") {
            } trailing: {
                NotchIconButton(symbol: showCores ? "square.grid.2x2" : "chart.bar.fill", size: 22,
                                help: showCores ? "Show all metrics" : "Show per-core load") {
                    showCores.toggle()
                    NotificationCenter.default.post(name: .notchTabContentChanged, object: "system")
                }
            }
            if module.cards.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "cpu").font(.system(size: 18)).foregroundStyle(Theme.tertiary)
                    Text("No cards shown").font(.system(size: 12, weight: .semibold))
                    Text("Turn cards on in System settings.").font(.system(size: 11)).foregroundStyle(Theme.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                if showCores && module.cards.contains(.cpu) { coreStrip }
                grid
                Spacer(minLength: 0)
                if !showCores { footer }
            }
        }
        .padding(.horizontal, 4)
        .onAppear { extras.setSettingsVisible(true) }
        .onDisappear { extras.setSettingsVisible(false) }
    }

    // MARK: grid

    private var grid: some View {
        let s = module.sample
        let cells = metricCells(s)
        let columns = Array(repeating: GridItem(.flexible(), spacing: 16, alignment: .topLeading), count: 4)
        return LazyVGrid(columns: columns, alignment: .leading, spacing: 10) {
            ForEach(cells) { cell in cell.view }
        }
    }

    private struct Cell: Identifiable {
        let id: String
        let view: AnyView
    }

    private func metricCells(_ s: SystemSample) -> [Cell] {
        var out: [Cell] = []
        func add(_ id: String, _ v: some View) { out.append(Cell(id: id, view: AnyView(v))) }
        let cards = module.cards
        if cards.contains(.cpu) {
            add("cpu", metric("CPU", "cpu", Theme.green, value: percent(s.cpu), bar: s.cpu, barTint: Theme.green, lines: [
                s.cpuUser.map { u in "\(Int((u * 100).rounded()))% user · \(Int(((s.cpuSystem ?? 0) * 100).rounded()))% sys" } ?? "Sampling…",
                s.load1.map { "Load \(String(format: "%.2f", $0))" } ?? ""
            ]))
            let gpu = extras.snapshot.gpuLoad
            add("gpu", metric("GPU", "cpu.fill", Theme.blue, value: gpu.map { "\(Int($0.rounded()))%" } ?? "—",
                              bar: gpu.map { $0 / 100 }, barTint: Theme.blue, lines: [gpu == nil ? "Not reported" : "Utilization"]))
        }
        if cards.contains(.memory) {
            let m = s.memory
            add("mem", metric("Memory", "memorychip", Theme.green, value: percent(m?.fraction), bar: m?.fraction, barTint: Theme.green, lines: [
                m.map { "\(bytes($0.used)) / \(bytes($0.total))" } ?? "",
                m.map { "Wired \(bytes($0.wired)) · \(bytes($0.compressed)) compressed" } ?? ""
            ]))
            let sw = s.swap
            add("swap", metric("Swap", "arrow.left.arrow.right", Theme.orange, value: sw.map { $0.used == 0 ? "Zero KB" : bytes($0.used) } ?? "—", bar: nil, barTint: .clear, lines: [
                "Pressure: \(m?.pressure ?? "—")",
                sw.map { $0.total > 0 ? "of \(bytes($0.total)) allocated" : "" } ?? ""
            ]))
        }
        if cards.contains(.disk) {
            let d = s.disk
            add("storage", metric("Storage", "internaldrive", Theme.green, value: percent(d?.fraction), bar: d?.fraction, barTint: Theme.green, lines: [
                d.map { "\(bytes($0.free)) free" } ?? "", d.map { "of \(bytes($0.total))" } ?? ""
            ]))
            let io = s.diskIO
            add("io", metric("Disk I/O", "arrow.up.arrow.down.square", Theme.blue, value: io.map { rate($0.read + $0.write) } ?? "n/a", bar: nil, barTint: .clear, lines: [
                io == nil ? "Not reported" : "\(rate(io!.read)) read",
                io.map { "\(rate($0.write)) write" } ?? ""
            ]))
        }
        if cards.contains(.network) {
            let n = s.network
            add("net", metric("Network", "network", Theme.green, value: n.map { rate($0.download) } ?? "—", bar: nil, barTint: .clear, lines: [
                n.map { "\(rate($0.upload)) up" } ?? "",
                extras.snapshot.localIP ?? ""
            ]))
        }
        if cards.contains(.battery) {
            if let b = s.battery {
                add("bat", metric("Battery", "battery.100", Theme.green, value: percent(b.fraction), bar: b.fraction, barTint: b.fraction < 0.2 ? Theme.red : Theme.green, lines: [
                    b.status == "Plugged in" || b.status == "On battery" ? (b.charging ? "Charging" : b.status) : b.status == "Charging" ? "Charging" : "Not Charging",
                    b.cycles.map { "\($0) cycles" + (b.health.map { " · \(Int(($0 * 100).rounded()))% health" } ?? "") } ?? ""
                ]))
            } else {
                add("bat", metric("Battery", "battery.100", Theme.green, value: "—", bar: nil, barTint: .clear, lines: [module.history.isEmpty ? "Sampling…" : "No battery"]))
            }
        }
        return out
    }

    private func metric(_ label: String, _ symbol: String, _ tint: Color, value: String, bar: Double?, barTint: Color, lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Image(systemName: symbol).font(.system(size: 9, weight: .semibold)).foregroundStyle(tint)
                Text(label).font(.system(size: 9.5, weight: .medium)).foregroundStyle(Theme.secondary)
            }
            Text(value).font(.system(size: 16, weight: .bold, design: .monospaced)).lineLimit(1).minimumScaleFactor(0.6)
            if let bar { NotchBar(value: bar, tint: barTint, height: 3) } else { Color.clear.frame(height: 3) }
            ForEach(Array(lines.filter { !$0.isEmpty }.enumerated()), id: \.offset) { _, line in
                Text(line).font(.system(size: 9)).foregroundStyle(Theme.tertiary).lineLimit(1).minimumScaleFactor(0.8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    // MARK: cores + footer

    private var coreStrip: some View {
        let cores = module.sample.cores
        return VStack(alignment: .leading, spacing: 3) {
            HStack {
                Label("Cores", systemImage: "cpu").font(.system(size: 9.5, weight: .medium)).foregroundStyle(Theme.secondary)
                Spacer()
                Text("\(SystemInfoStatic.cores)  \(percent(module.sample.cpu)) total").font(.system(size: 9.5, weight: .medium)).monospacedDigit().foregroundStyle(Theme.secondary)
            }
            HStack(alignment: .bottom, spacing: 3) {
                ForEach(Array(cores.enumerated()), id: \.offset) { _, load in
                    VStack(spacing: 2) {
                        ZStack(alignment: .bottom) {
                            RoundedRectangle(cornerRadius: 2).fill(Color.white.opacity(0.08))
                            RoundedRectangle(cornerRadius: 2).fill(Theme.green).frame(height: max(1.5, 26 * load))
                        }
                        .frame(height: 26)
                        Text("\(Int((load * 100).rounded()))").font(.system(size: 7, weight: .medium)).monospacedDigit().foregroundStyle(Theme.tertiary)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        }
    }

    private var footer: some View {
        let thermal: String = {
            switch ProcessInfo.processInfo.thermalState {
            case .nominal: "Nominal"
            case .fair: "Fair"
            case .serious: "Serious"
            case .critical: "Critical"
            @unknown default: "—"
            }
        }()
        let up = Int(ProcessInfo.processInfo.systemUptime)
        let uptime = up >= 86_400 ? "\(up / 86_400)d \(up % 86_400 / 3600)h" : up >= 3600 ? "\(up / 3600)h \(up % 3600 / 60)m" : "\(up / 60)m"
        return HStack(spacing: 18) {
            footItem("Chip", SystemInfoStatic.chip.replacingOccurrences(of: "Apple ", with: ""), "cpu")
            footItem("Cores", SystemInfoStatic.cores, "square.grid.3x3")
            footItem("Uptime", uptime, "clock")
            footItem("Thermal", thermal, "thermometer.medium")
            footItem("macOS", SystemInfoStatic.macOS, "apple.logo")
            Spacer(minLength: 0)
        }
        .padding(.top, 6)
        .overlay(alignment: .top) { Rectangle().fill(Theme.divider).frame(height: 1) }
    }

    private func footItem(_ label: String, _ value: String, _ symbol: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 9)).foregroundStyle(Theme.tertiary)
            VStack(alignment: .leading, spacing: 0) {
                Text(label).font(.system(size: 8.5)).foregroundStyle(Theme.tertiary)
                Text(value).font(.system(size: 9.5, weight: .semibold)).lineLimit(1)
            }
        }
    }

    // MARK: formatting

    private func percent(_ value: Double?) -> String {
        value?.bnPercent ?? "—"
    }

    private func bytes(_ value: Int64) -> String {
        BNFormat.bytes(value, binary: true)
    }

    private func rate(_ value: Double) -> String {
        BNFormat.bytes(Int64(value)) + "/s"
    }
}
