import Combine
import IOBluetooth
import CoreBluetooth
import SwiftUI

@MainActor
final class DeviceBatteryModule: NSObject, NotchModule, ObservableObject {
    let id = "battery"
    let title = "Devices"
    let symbol = "airpodspro"
    let category = ModuleCategory.system
    let summary = "Battery levels of AirPods, mice, keyboards and more, with a banner when they connect."
    let hasNotchTab = true
    var preferredHeight: CGFloat {
        let n = devices.count
        if needsBluetoothPrompt || bluetoothDenied || n == 0 { return 100 }
        if UserDefaults.standard.bool(forKey: prefKey("battery", "listMode")) {
            return min(32 + 16 + CGFloat(n) * 34, 260)
        }
        let rows = CGFloat((n + 2) / 3)
        return min(32 + 20 + rows * 76 + (rows - 1) * 12, 260)
    }
    private var heightWatch: AnyCancellable?
    let permissions: [PermissionKind] = [.bluetooth]

    @AppStorage(prefKey("battery", "muteConnect")) fileprivate var muteConnect = false {
        didSet { objectWillChange.send() }
    }
    @AppStorage(prefKey("battery", "lowThreshold")) fileprivate var lowThreshold = 15 {
        didSet { objectWillChange.send() }
    }
    @Published fileprivate var devices: [DeviceBatteryReading] = []
    @Published fileprivate var hasScanned = false
    @Published fileprivate private(set) var scanFailed = false
    @Published fileprivate private(set) var bluetoothDenied = false
    @Published fileprivate private(set) var needsBluetoothPrompt = CBManager.authorization == .notDetermined

    private let queue = DispatchQueue(label: "BetterNotch.deviceBatteries", qos: .utility)
    private var timer: Timer?
    private var connectObserver: IOBluetoothUserNotification?
    private var disconnectObservers: [String: IOBluetoothUserNotification] = [:]
    private var scanID: UUID?
    private var scanWork: DispatchWorkItem?
    private var nextPeriodicScan = -Double.infinity
    private var refreshRequested = false
    private var eventRefresh: Task<Void, Never>?
    private var pendingConnections: [String: (name: String, expires: Date)] = [:]
    private var lowDevices: Set<String> = []
    private var bannerTask: Task<Void, Never>?
    private var banners: [(device: DeviceBatteryReading, level: DeviceBatteryReading.Level, low: Bool)] = []
    private let activityID = "battery.deviceBanner"

    var tabIsEmpty: Bool { hasScanned && devices.isEmpty && !scanFailed && !bluetoothDenied && !needsBluetoothPrompt && CBManager.authorization == .allowedAlways }
    private var tabWatch: AnyCancellable?

    func start() {
        tabWatch = NotchTabEmptyWatch.make(moduleID: "battery", isEmpty: { [weak self] in self?.tabIsEmpty ?? false }, publishers: [objectWillChange.map { _ in () }.eraseToAnyPublisher()])
        heightWatch = NotchHeightWatch.make(moduleID: "battery", height: { [weak self] in self?.preferredHeight ?? 100 },
                                            publishers: [objectWillChange.map { _ in () }.eraseToAnyPublisher()])
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, ProcessInfo.processInfo.systemUptime >= self.nextPeriodicScan else { return }
                self.refresh()
            }
        }
        timer?.tolerance = 6
        // IOBluetooth blocks the calling thread until the user answers the Bluetooth privacy
        // prompt, so never touch it before access is granted. CoreBluetooth asks asynchronously.
        if CBManager.authorization == .allowedAlways {
            registerConnectNotifications()
        }
        // When not determined, the prompt waits for the user's "Allow Bluetooth" tap.
        refresh()
    }

    /// Creates the CoreBluetooth probe, which shows the system Bluetooth privacy prompt.
    fileprivate func requestBluetooth() {
        guard timer != nil, CBManager.authorization == .notDetermined, authorizationProbe == nil else { return }
        authorizationProbe = CBCentralManager(delegate: self, queue: nil, options: [CBCentralManagerOptionShowPowerAlertKey: false])
    }

    private var authorizationProbe: CBCentralManager?
    private var bluetoothAllowed: Bool { CBManager.authorization == .allowedAlways }

    private func registerConnectNotifications() {
        guard connectObserver == nil, timer != nil, bluetoothAllowed else { return }
        connectObserver = IOBluetoothDevice.register(forConnectNotifications: self,
                                                     selector: #selector(connected(_:device:)))
    }

    func stop() {
        tabWatch = nil
        heightWatch = nil
        timer?.invalidate()
        timer = nil
        authorizationProbe?.delegate = nil
        authorizationProbe = nil
        connectObserver?.unregister()
        connectObserver = nil
        for observer in disconnectObservers.values { observer.unregister() }
        disconnectObservers.removeAll()
        eventRefresh?.cancel()
        eventRefresh = nil
        bannerTask?.cancel()
        bannerTask = nil
        banners.removeAll()
        scanID = nil
        scanWork?.cancel()
        scanWork = nil
        nextPeriodicScan = -Double.infinity
        refreshRequested = false
        pendingConnections.removeAll()
        lowDevices.removeAll()
        devices.removeAll()
        hasScanned = false
        scanFailed = false
        bluetoothDenied = false
        needsBluetoothPrompt = CBManager.authorization == .notDetermined
        LiveActivityCenter.shared.remove(activityID)
    }

    @objc private nonisolated func connected(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        let token = ObjectIdentifier(notification)
        guard let address = DeviceBatteryScanner.address(device.addressString) else { return }
        let addressString = device.addressString
        let name = device.name ?? ""
        Task { @MainActor in
            guard let observer = connectObserver, ObjectIdentifier(observer) == token else { return }
            if let device = IOBluetoothDevice(addressString: addressString) {
                watchDisconnect(device, address: address)
            }
            pendingConnections[address] = (name, Date().addingTimeInterval(120))
            refreshAfterEvent()
        }
    }

    @objc private nonisolated func disconnected(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        let token = ObjectIdentifier(notification)
        guard let address = DeviceBatteryScanner.address(device.addressString) else { return }
        let name = device.name
        Task { @MainActor in
            guard let observer = disconnectObservers[address], ObjectIdentifier(observer) == token else { return }
            disconnectObservers.removeValue(forKey: address)?.unregister()
            pendingConnections[address] = nil
            lowDevices.remove(address)
            devices.removeAll { $0.address == address || ($0.address == nil && $0.name == name) }
            banners.removeAll { $0.device.address == address }
            refreshAfterEvent()
        }
    }

    private static func dashed(_ address: String) -> String {
        address.enumerated().map { (index: Int, ch: Character) in (index != 0 && index % 2 == 0 ? "-" : "") + String(ch) }.joined()
    }

    private func watchDisconnect(_ device: IOBluetoothDevice, address: String) {
        guard disconnectObservers[address] == nil else { return }
        disconnectObservers[address] = device.register(forDisconnectNotification: self,
                                                        selector: #selector(disconnected(_:device:)))
    }

    private func refreshAfterEvent() {
        if scanID != nil { refreshRequested = true }
        eventRefresh?.cancel()
        eventRefresh = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.eventRefresh = nil
            self?.refresh()
        }
    }

    private func refresh() {
        guard timer != nil, eventRefresh == nil else { return }
        let authorization = CBManager.authorization
        needsBluetoothPrompt = authorization == .notDetermined
        bluetoothDenied = authorization == .denied || authorization == .restricted
        // Not asked yet: no scan (system_profiler may touch Bluetooth) until the user allows it.
        if needsBluetoothPrompt { return }
        if bluetoothDenied {
            devices = []
            lowDevices = []
            banners = []
            bannerTask?.cancel()
            bannerTask = nil
            LiveActivityCenter.shared.remove(activityID)
            return
        }
        guard scanID == nil else {
            refreshRequested = true
            return
        }
        let id = UUID()
        scanID = id
        lastScanStart = ProcessInfo.processInfo.systemUptime
        let work = DispatchWorkItem { [weak self] in
            let result = DeviceBatteryScanner.scan()
            var connected = Set<String>()
            for address in (CBManager.authorization == .allowedAlways ? result?.compactMap(\.address) : nil) ?? [] {
                let bytes = address.enumerated().map { index, character in
                    (index != 0 && index % 2 == 0 ? "-" : "") + String(character)
                }.joined()
                if IOBluetoothDevice(addressString: bytes)?.isConnected() == true { connected.insert(address) }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.scanID == id else { return }
                self.scanID = nil
                self.scanWork = nil
                if self.refreshRequested {
                    self.refreshRequested = false
                    self.refresh()
                } else if let result, !self.bluetoothDenied {
                    self.scanFailed = false
                    self.update(result, connected: connected)
                    // Devices missing from Bluetooth notifications still get discovered by the fallback.
                    self.nextPeriodicScan = self.devices.isEmpty ? ProcessInfo.processInfo.systemUptime + 110 : -.infinity
                } else { self.scanFailed = true }
            }
        }
        scanWork = work
        queue.async(execute: work)
    }

    private func update(_ readings: [DeviceBatteryReading], connected: Set<String>) {
        let oldDevices = Dictionary(uniqueKeysWithValues: devices.map { ($0.id, $0) })
        let charged = readings.filter { !$0.levels.isEmpty }
        if devices != charged { devices = charged }
        pendingConnections = pendingConnections.filter { $0.value.expires > Date() }
        var currentLowDevices = Set<String>()

        for reading in readings {
            if bluetoothAllowed, let address = reading.address, disconnectObservers[address] == nil {
                if connected.contains(address), let device = IOBluetoothDevice(addressString: DeviceBatteryModule.dashed(address)) {
                    watchDisconnect(device, address: address)
                }
            }
            guard let primary = reading.primary, let lowest = reading.lowest else { continue }
            let pending = pendingConnections.first { address, connection in
                reading.address == address ||
                (reading.address == nil && reading.name.caseInsensitiveCompare(connection.name) == .orderedSame)
            }
            if let pending { pendingConnections[pending.key] = nil }
            let joined = pending != nil || (hasScanned && oldDevices[reading.id] == nil)
            let low = lowest.percent < lowThreshold
            if low { currentLowDevices.insert(reading.id) }
            let newlyLow = low && !lowDevices.contains(reading.id)
            if newlyLow {
                banners.append((reading, lowest, true))
            } else if joined && !muteConnect {
                banners.append((reading, primary, false))
            }
        }
        lowDevices = currentLowDevices
        if banners.count > 16 { banners.removeFirst(banners.count - 16) }
        if !hasScanned { hasScanned = true }
        displayBanners()
    }

    private func displayBanners() {
        guard bannerTask == nil, !banners.isEmpty else { return }
        bannerTask = Task { [weak self] in
            while !Task.isCancelled {
                guard self?.showNextBanner() == true else { break }
                try? await Task.sleep(for: .seconds(3))
            }
            if !Task.isCancelled { self?.bannerTask = nil }
        }
    }

    private func showNextBanner() -> Bool {
        if muteConnect { banners.removeAll { !$0.low } }
        guard !banners.isEmpty else { return false }
        let (device, level, low) = banners.removeFirst()
        LiveActivityCenter.shared.flash(.init(
            id: activityID, priority: low ? 105 : 100,
            leading: AnyView(Image(systemName: device.symbol)
                .foregroundStyle(low ? Color.orange : Theme.accent).accessibilityHidden(true)),
            trailing: AnyView(Text("\(level.percent)%").font(.system(size: 12, weight: .semibold)).monospacedDigit()),
            below: AnyView(Text(low ? "\(device.name) · \(level.label == "Battery" ? "Low battery" : "Low \(level.label.lowercased()) battery")" : device.name)
                .font(.system(size: 11)).lineLimit(1).padding(.horizontal, 12))
        ), seconds: 2.8)
        return true
    }

    func notchView() -> AnyView { AnyView(DeviceBatteryNotchView(module: self).onAppear { self.refreshIfStale() }) }

    private var lastScanStart = -Double.infinity
    fileprivate func refreshIfStale() {
        guard ProcessInfo.processInfo.systemUptime - lastScanStart >= 15 else { return }
        refresh()
    }

    fileprivate func rescan() { nextPeriodicScan = -.infinity; refresh() }

    func widgetView() -> AnyView? { AnyView(DeviceBatteryWidget(module: self).onAppear { self.refreshIfStale() }) }

    func settingsView() -> AnyView? { AnyView(DeviceBatterySettings(module: self)) }
}

private struct DeviceBatterySettings: View {
    @ObservedObject var module: DeviceBatteryModule

    var body: some View {
        Form {
            Section("Bluetooth") {
                Text("Battery levels are only available for connected devices that report them. Some devices report one combined level.")
                    .foregroundStyle(.secondary)
                if module.bluetoothDenied { PermissionNeededView(kind: .bluetooth) }
                else { Button("Open Bluetooth Privacy Settings") { Permissions.request(.bluetooth) } }
                if module.scanFailed { Text("Could not read device batteries. Better Notch will retry.") }
            }
            Section("Banners") {
                Toggle("Mute connection banners", isOn: $module.muteConnect)
                Stepper("Low battery threshold: \(module.lowThreshold)%", value: $module.lowThreshold, in: 1...100)
            }
        }
        .formStyle(.grouped)
    }
}

private struct DeviceBatteryWidget: View {
    @ObservedObject var module: DeviceBatteryModule
    @Environment(\.dashboardTitlesWidget) private var titled

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !titled { NotchLabel(text: "Devices") }
            if module.needsBluetoothPrompt {
                Text("Show battery levels of AirPods, mice and keyboards")
                    .font(.system(size: 11)).foregroundStyle(Theme.secondary).lineLimit(3)
                NotchPillButton(title: "Allow Bluetooth") { module.requestBluetooth() }
            } else if module.bluetoothDenied || module.scanFailed || module.devices.isEmpty {
                Text(module.bluetoothDenied ? "Bluetooth access needed" :
                        module.scanFailed ? "Battery readings unavailable" :
                        module.hasScanned ? "No battery levels reported" : "Checking Bluetooth…")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.secondary)
                    .lineLimit(3)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 7) {
                        ForEach(module.devices) { device in
                            if let primary = device.primary {
                                row(device, primary: primary)
                            }
                        }
                    }
                }
            }
        }
    }

    private func row(_ device: DeviceBatteryReading, primary: DeviceBatteryReading.Level) -> some View {
        let low = (device.lowest?.percent ?? primary.percent) < module.lowThreshold
        let tint = low ? Color.orange : Theme.accent
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Label(device.name, systemImage: device.symbol)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if primary.label == "Battery" {
                    Text("\(primary.percent)%").monospacedDigit().foregroundStyle(tint)
                }
            }
            if primary.label != "Battery" {
                Text(device.levels.map { "\($0.label.prefix(1)) \($0.percent)%" }.joined(separator: "  "))
                    .monospacedDigit().foregroundStyle(Theme.secondary)
                    .lineLimit(1).minimumScaleFactor(0.7)
            }
            NotchBar(value: Double(primary.percent) / 100, tint: tint, height: 3)
                .accessibilityHidden(true)
        }
        .font(.system(size: 10, weight: .medium))
        .notchHelp(device.name + " · " + device.levels.map { "\($0.label) \($0.percent)%" }.joined(separator: ", "))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(device.name)
        .accessibilityValue(device.levels.map { "\($0.label) \($0.percent) percent" }.joined(separator: ", "))
    }
}


extension DeviceBatteryModule: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Task { @MainActor in
            guard CBManager.authorization != .notDetermined else { return }
            self.authorizationProbe?.delegate = nil
            self.authorizationProbe = nil
            self.registerConnectNotifications()
            self.refresh()
        }
    }
}

// MARK: - Notch tab (Bluetooth)

private struct DeviceBatteryNotchView: View {
    @ObservedObject var module: DeviceBatteryModule
    @AppStorage(prefKey("battery", "listMode")) private var listMode = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            NotchHeader("Bluetooth", chip: {
                Image(systemName: "airpodspro").font(.system(size: 11)).foregroundStyle(Theme.secondary)
            }, trailing: {
                NotchIconButton(symbol: listMode ? "square.grid.2x2" : "list.bullet", size: 22,
                                help: listMode ? "Grid view" : "List view") {
                    listMode.toggle()
                    NotificationCenter.default.post(name: .notchTabContentChanged, object: "battery")
                }
                NotchIconButton(symbol: "arrow.clockwise", size: 22, help: "Refresh") { module.rescan() }
            })
            NotchDashedContainer {
                if module.needsBluetoothPrompt {
                    HStack(spacing: 10) {
                        Image(systemName: "airpodspro").font(.system(size: 18)).foregroundStyle(Theme.tertiary)
                        Text("Show battery levels of AirPods, mice and keyboards")
                            .font(.system(size: 11)).foregroundStyle(Theme.secondary)
                        NotchPillButton(title: "Allow Bluetooth") { module.requestBluetooth() }
                    }
                } else if module.bluetoothDenied {
                    message("lock.shield", "Bluetooth access needed", "Allow Better Notch in Privacy & Security.")
                } else if module.scanFailed && module.devices.isEmpty {
                    message("exclamationmark.triangle", "Battery readings unavailable", "Better Notch will retry.")
                } else if module.devices.isEmpty {
                    message("airpodspro", module.hasScanned ? "No battery levels reported" : "Checking Bluetooth…",
                            module.hasScanned ? "Connected devices that report a battery appear here." : "")
                } else if listMode {
                    ScrollView { VStack(spacing: 4) { ForEach(module.devices) { listRow($0) } }.padding(8) }
                } else {
                    ScrollView {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10, alignment: .top), count: 3), spacing: 12) {
                            ForEach(module.devices) { gridCell($0) }
                        }.padding(10)
                    }
                }
            }
        }
        .padding(.horizontal, 4)
    }

    private func message(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 18)).foregroundStyle(Theme.tertiary)
            Text(title).font(.system(size: 12, weight: .semibold))
            if !detail.isEmpty { Text(detail).font(.system(size: 10)).foregroundStyle(Theme.secondary).lineLimit(1) }
        }
    }

    private func gridCell(_ d: DeviceBatteryReading) -> some View {
        VStack(spacing: 5) {
            Text(d.name).font(.system(size: 11, weight: .bold)).lineLimit(1)
            Image(systemName: d.symbol).font(.system(size: 26, weight: .light)).frame(height: 30)
            if d.levels.count > 1 {
                HStack(spacing: 4) {
                    ForEach(d.levels.sorted { order($0.label) < order($1.label) }) { l in
                        NotchBatteryPill(percent: l.percent).notchHelp("\(l.label) \(l.percent)%")
                    }
                }
            } else if let l = d.levels.first {
                NotchBatteryPill(percent: l.percent)
            }
        }
        .frame(maxWidth: .infinity)
        .notchHelp(d.name + " · " + d.levels.map { "\($0.label) \($0.percent)%" }.joined(separator: ", "))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(d.name)
        .accessibilityValue(d.levels.map { "\($0.label) \($0.percent) percent" }.joined(separator: ", "))
    }

    private func order(_ label: String) -> Int { label == "Left" ? 0 : label == "Case" ? 1 : label == "Right" ? 2 : 3 }

    private func listRow(_ d: DeviceBatteryReading) -> some View {
        NotchRow {
            HStack(spacing: 10) {
                Image(systemName: d.symbol).font(.system(size: 15)).frame(width: 22)
                Text(d.name).font(.system(size: 11, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 8)
                if let p = d.primary, d.levels.count == 1 {
                    NotchBar(value: Double(p.percent) / 100, tint: p.percent < module.lowThreshold ? Theme.orange : Theme.green, height: 3)
                        .frame(width: 90)
                }
                ForEach(d.levels.sorted { order($0.label) < order($1.label) }) { l in
                    HStack(spacing: 3) {
                        if d.levels.count > 1 { Text(String(l.label.prefix(1))).font(.system(size: 8, weight: .bold)).foregroundStyle(Theme.tertiary) }
                        NotchBatteryPill(percent: l.percent)
                    }
                }
            }
        }
    }
}
