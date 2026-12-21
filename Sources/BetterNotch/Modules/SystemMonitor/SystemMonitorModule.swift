import SwiftUI

@MainActor
final class SystemMonitorModule: NotchModule, ObservableObject {
    let id = "system"
    let title = "System"
    let symbol = "cpu"
    let category = ModuleCategory.system
    let summary = "CPU, memory, disk, network and battery at a glance, with history graphs."
    let hasNotchTab = true
    let preferredHeight: CGFloat = 190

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
        }
    }
    @AppStorage(prefKey("system", "hiddenCards")) private var hiddenCards = ""
    @Published fileprivate var history: [SystemSample] = []

    private let queue = DispatchQueue(label: "BetterNotch.systemSampler", qos: .utility)
    private var sampler: SystemSampler?
    private var timer: Timer?
    private var sampleWork: DispatchWorkItem?
    private var visibleViews = 0
    private var highCPUSince: TimeInterval?
    private var cpuAlerted = false
    private var batteryAlerted = false

    fileprivate var sample: SystemSample { history.last ?? SystemSample() }
    fileprivate var cards: [SystemMonitorCard] {
        let hidden = Set(hiddenCards.split(separator: ",").map(String.init))
        return SystemMonitorCard.allCases.filter { !hidden.contains($0.rawValue) }
    }

    func start() {
        guard sampler == nil else { return }
        sampler = SystemSampler()
        SystemExtras.shared.start()
        scheduleTimer()
        refresh()
    }

    func stop() {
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
        guard sampler != nil else { return }
        let period = max(1, interval)
        timer = Timer.scheduledTimer(withTimeInterval: period, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        timer?.tolerance = period * 0.1
    }

    private func refresh() {
        guard let sampler, sampleWork == nil else { return }
        let showProcesses = visibleViews > 0 && cards.contains(.cpu)
        let work = DispatchWorkItem { [weak self] in
            let result = autoreleasepool { sampler.sample(showProcesses: showProcesses) }
            let networkBaseline = sampler.physicalNetworkBaseline
            DispatchQueue.main.async { [weak self] in
                guard let self, self.sampler === sampler else { return }
                self.sampleWork = nil
                self.checkAlerts(result)
                var history = self.history
                if history.count == 60 { history.removeFirst() }
                history.append(result)
                self.history = history
                SystemExtras.shared.updateSystemSample(cpu: result.cpu, networkBaseline: networkBaseline)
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
                flash("system.cpu", symbol: "cpu", label: "High CPU", value: cpu.formatted(.percent.precision(.fractionLength(0))))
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
                          value: battery.fraction.formatted(.percent.precision(.fractionLength(0))))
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
                self.refresh()
            }
            .onDisappear { self.visibleViews = max(0, self.visibleViews - 1) })
    }

    func widgetView() -> AnyView? { AnyView(SystemMonitorWidget(module: self)) }

    func settingsView() -> AnyView? { AnyView(SystemMonitorSettings(module: self)) }

    func quickActions() -> [QuickAction] { SystemExtras.shared.quickActions() }

    fileprivate func setVisible(_ visible: Bool, for card: SystemMonitorCard) {
        let current = cards
        let hidden = SystemMonitorCard.allCases.filter { $0 == card ? !visible : !current.contains($0) }
        hiddenCards = hidden.map(\.rawValue).joined(separator: ",")
        objectWillChange.send()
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

private struct SystemMonitorView: View {
    @ObservedObject var module: SystemMonitorModule

    var body: some View {
        if module.cards.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: "cpu").font(.system(size: 22)).foregroundStyle(Theme.tertiary)
                Text("No cards shown").font(.system(size: 12, weight: .semibold))
                Text("Turn cards on in System settings.").font(.system(size: 11)).foregroundStyle(Theme.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            HStack(spacing: 7) {
                ForEach(module.cards) { card in
                    NotchCard(padding: 8) {
                        VStack(alignment: .leading, spacing: 5) {
                            Label(card.rawValue, systemImage: card.symbol)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Theme.secondary)
                                .labelStyle(.titleAndIcon)
                                .symbolRenderingMode(.hierarchical)
                            contents(card)
                        }
                        .lineLimit(1)
                    }
                    .frame(minWidth: 0, maxWidth: .infinity)
                }
            }
        }
    }

    @ViewBuilder
    private func contents(_ card: SystemMonitorCard) -> some View {
        let sample = module.sample
        switch card {
        case .cpu:
            metric(percent(sample.cpu))
            SystemMonitorSparkline(values: module.history.map(\.cpu))
            Text("Top processes").foregroundStyle(Theme.secondary)
            ForEach(Array(sample.processes.enumerated()), id: \.offset) { _, process in
                detail(process.name, percent(process.cpu / 100))
                    .help(process.name)
            }
        case .memory:
            metric(percent(sample.memory?.fraction))
            SystemMonitorSparkline(values: module.history.map { $0.memory?.fraction })
            detail("Used", bytes(sample.memory?.used))
            detail("Wired", bytes(sample.memory?.wired))
            detail("Compressed", bytes(sample.memory?.compressed))
            detail("Pressure", sample.memory?.pressure ?? "—")
        case .disk:
            metric(bytes(sample.disk?.free))
            SystemMonitorSparkline(values: module.history.map { $0.disk?.fraction })
            detail("Free", percent(sample.disk.map { 1 - $0.fraction }))
            detail("Capacity", bytes(sample.disk?.total))
        case .network:
            metric(rate(sample.network?.download))
            let down = module.history.map { $0.network?.download }
            let up = module.history.map { $0.network?.upload }
            let peak = max(1, (down + up).compactMap { $0 }.max() ?? 1)
            ZStack {
                SystemMonitorSparkline(values: down.map { $0.map { $0 / peak } })
                SystemMonitorSparkline(values: up.map { $0.map { $0 / peak } }, tint: .blue)
            }
            detail("Down", rate(sample.network?.download), tint: Theme.accent)
            detail("Up", rate(sample.network?.upload), tint: .blue)
        case .battery:
            metric(percent(sample.battery?.fraction))
            SystemMonitorSparkline(values: module.history.map { $0.battery?.fraction })
            if let battery = sample.battery {
                Text(battery.status).foregroundStyle(Theme.secondary)
                if battery.charging || !battery.onAC {
                    detail(battery.charging ? "Until full" : "Remaining", battery.minutes.map(duration) ?? "—")
                }
                detail("Cycles", battery.cycles.map(String.init) ?? "—")
                detail("Health", percent(battery.health))
            } else {
                Text(module.history.isEmpty ? "Sampling…" : "No battery").foregroundStyle(Theme.secondary)
            }
        }
    }

    private func metric(_ value: String) -> some View {
        Text(value)
            .font(.system(size: 22, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .minimumScaleFactor(0.6)
            .lineLimit(1)
    }

    private func detail(_ name: String, _ value: String, tint: Color = .white) -> some View {
        HStack(spacing: 3) {
            Text(name).foregroundStyle(Theme.secondary)
            Spacer(minLength: 0)
            Text(value).monospacedDigit().foregroundStyle(tint).layoutPriority(1)
        }
        .font(.system(size: 10))
        .accessibilityElement(children: .combine)
    }

    private func percent(_ value: Double?) -> String {
        value?.formatted(.percent.precision(.fractionLength(0))) ?? "—"
    }

    private func bytes(_ value: Int64?) -> String {
        guard let value else { return "—" }
        return ByteCountFormatter.string(fromByteCount: value, countStyle: .memory)
    }

    private func rate(_ value: Double?) -> String {
        guard let value else { return "—" }
        return ByteCountFormatter.string(fromByteCount: Int64(value), countStyle: .decimal) + "/s"
    }

    private func duration(_ minutes: Int) -> String {
        minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m" : "\(minutes)m"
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
        .frame(height: 27)
        .accessibilityHidden(true)
    }
}

private struct SystemMonitorWidget: View {
    @ObservedObject var module: SystemMonitorModule

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            NotchLabel(text: "System")
            HStack(spacing: 10) {
                ring("CPU", value: module.sample.cpu)
                ring("RAM", value: module.sample.memory?.fraction)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func ring(_ label: String, value: Double?) -> some View {
        let percent = value?.formatted(.percent.precision(.fractionLength(0))) ?? "—"
        return VStack(spacing: 4) {
            ZStack {
                Circle().stroke(Color.white.opacity(0.1), lineWidth: 4)
                Circle().trim(from: 0, to: value ?? 0)
                    .stroke((value ?? 0) > 0.9 ? Color.orange : Theme.accent, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Text(percent).font(.system(size: 11, weight: .semibold)).monospacedDigit()
            }
            .frame(width: 46, height: 46)
            Text(label).font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(value == nil ? "Unavailable" : percent)
    }
}
