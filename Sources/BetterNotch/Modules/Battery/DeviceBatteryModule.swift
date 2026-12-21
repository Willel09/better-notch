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
    let hasNotchTab = false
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

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, ProcessInfo.processInfo.systemUptime >= self.nextPeriodicScan else { return }
                self.refresh()
            }
        }
        timer?.tolerance = 6
        connectObserver = IOBluetoothDevice.register(forConnectNotifications: self,
                                                     selector: #selector(connected(_:device:)))
        refresh()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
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
        bluetoothDenied = authorization == .denied || authorization == .restricted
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
        let work = DispatchWorkItem { [weak self] in
            let result = DeviceBatteryScanner.scan()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.scanID == id else { return }
                self.scanID = nil
                self.scanWork = nil
                if self.refreshRequested {
                    self.refreshRequested = false
                    self.refresh()
                } else if let result, !self.bluetoothDenied {
                    self.scanFailed = false
                    self.update(result)
                    // Devices missing from Bluetooth notifications still get discovered by the fallback.
                    self.nextPeriodicScan = self.devices.isEmpty ? ProcessInfo.processInfo.systemUptime + 110 : -.infinity
                } else { self.scanFailed = true }
            }
        }
        scanWork = work
        queue.async(execute: work)
    }

    private func update(_ readings: [DeviceBatteryReading]) {
        let oldDevices = Dictionary(uniqueKeysWithValues: devices.map { ($0.id, $0) })
        let charged = readings.filter { !$0.levels.isEmpty }
        if devices != charged { devices = charged }
        pendingConnections = pendingConnections.filter { $0.value.expires > Date() }
        var currentLowDevices = Set<String>()

        for reading in readings {
            if let address = reading.address, disconnectObservers[address] == nil {
                let bytes = address.enumerated().map { index, character in
                    (index != 0 && index % 2 == 0 ? "-" : "") + String(character)
                }.joined()
                if let device = IOBluetoothDevice(addressString: bytes), device.isConnected() {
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

    func widgetView() -> AnyView? { AnyView(DeviceBatteryWidget(module: self).onAppear { self.refresh() }) }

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

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            NotchLabel(text: "Devices")
            if module.bluetoothDenied || module.scanFailed || module.devices.isEmpty {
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
        .help(device.name + " · " + device.levels.map { "\($0.label) \($0.percent)%" }.joined(separator: ", "))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(device.name)
        .accessibilityValue(device.levels.map { "\($0.label) \($0.percent) percent" }.joined(separator: ", "))
    }
}
