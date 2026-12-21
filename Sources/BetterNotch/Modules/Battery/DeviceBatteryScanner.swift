import Foundation

struct DeviceBatteryReading: Identifiable, Equatable {
    struct Level: Identifiable, Equatable {
        let label: String
        let percent: Int
        var id: String { label }
    }

    let id: String
    let address: String?
    let name: String
    let symbol: String
    let levels: [Level]

    var primary: Level? {
        levels.filter { $0.label != "Case" }.min { $0.percent < $1.percent } ?? levels.first
    }

    var lowest: Level? { levels.min { $0.percent < $1.percent } }
}

enum DeviceBatteryScanner {
    static func scan() -> [DeviceBatteryReading]? {
        let ioreg = Shell.run("/usr/sbin/ioreg", ["-a", "-r", "-k", "BatteryPercent", "-l"])
        let profiler = Shell.run("/usr/sbin/system_profiler", ["SPBluetoothDataType", "-json", "-timeout", "8"])
        let profiled = profiler.status == 0 ? profileReadings(profiler.out) : nil
        let registry = ioreg.status == 0 ? registryReadings(ioreg.out) : nil
        guard profiled != nil || registry != nil else { return nil }
        var devices = profiled ?? []
        for reading in registry ?? [] {
            if let index = devices.firstIndex(where: { device in
                device.id == reading.id ||
                ((device.address == nil || reading.address == nil) &&
                 device.name.caseInsensitiveCompare(reading.name) == .orderedSame)
            }) {
                if devices[index].levels.isEmpty {
                    let match = devices[index]
                    devices[index] = DeviceBatteryReading(id: match.id, address: match.address, name: match.name,
                                                          symbol: reading.symbol, levels: reading.levels)
                }
            } else {
                devices.append(reading)
            }
        }
        return devices.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func address(_ value: Any?) -> String? {
        if let bytes = value as? Data, bytes.count == 6 {
            return bytes.map { String(format: "%02X", $0) }.joined()
        }
        guard let value = value as? String else { return nil }
        let normalized = value.filter { $0 != ":" && $0 != "-" }.uppercased()
        return normalized.utf8.count == 12 && normalized.utf8.allSatisfy {
            (48...57).contains($0) || (65...70).contains($0)
        } ? normalized : nil
    }

    private static func profileReadings(_ text: String) -> [DeviceBatteryReading]? {
        guard let json = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              let sections = json["SPBluetoothDataType"] as? [[String: Any]] else { return nil }

        var devices: [String: DeviceBatteryReading] = [:]
        for section in sections {
            // macOS may keep cached percentages under device_not_connected.
            guard let connected = section["device_connected"] as? [[String: Any]] else { continue }
            for entry in connected {
                for (name, value) in entry {
                    guard let info = value as? [String: Any] else { continue }
                    let address = address(info["device_address"])
                    let id = address ?? "name:\(name.lowercased())"
                    let parts = [("Left", "device_batteryLevelLeft"), ("Right", "device_batteryLevelRight"),
                                 ("Case", "device_batteryLevelCase")]
                    var levels = parts.compactMap { label, key in
                        percent(info[key]).map { DeviceBatteryReading.Level(label: label, percent: $0) }
                    }
                    if levels.isEmpty, let charge = percent(info["device_batteryLevel"] ?? info["device_batteryLevelMain"]) {
                        levels = [.init(label: "Battery", percent: charge)]
                    }
                    let kind = info["device_minorType"] as? String ?? ""
                    devices[id] = .init(id: id, address: address, name: name,
                                        symbol: symbol(for: name + " " + kind, earbuds: levels.contains { $0.label == "Left" || $0.label == "Right" }),
                                        levels: levels)
                }
            }
        }
        return Array(devices.values)
    }

    private static func registryReadings(_ text: String) -> [DeviceBatteryReading]? {
        if text.isEmpty { return [] }
        guard let entries = (try? PropertyListSerialization.propertyList(from: Data(text.utf8), format: nil)) as? [[String: Any]] else {
            return nil
        }
        var devices: [DeviceBatteryReading] = []
        func visit(_ entry: [String: Any], name inheritedName: String?, transport inheritedTransport: String?,
                   address inheritedAddress: String?) {
            let name = (entry["Product"] as? String ?? entry["ProductName"] as? String ??
                        entry["DeviceName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? inheritedName
            let registryName = entry["IORegistryEntryName"] as? String ?? ""
            let transport = entry["Transport"] as? String ?? inheritedTransport
            let address = address(entry["DeviceAddress"] ?? entry["BluetoothDeviceAddress"]) ?? inheritedAddress
            let bluetooth = transport?.localizedCaseInsensitiveContains("bluetooth") ??
                            (address != nil || registryName.localizedCaseInsensitiveContains("bluetooth"))
            if bluetooth, let charge = percent(entry["BatteryPercent"]), let name, !name.isEmpty {
                let serial = entry["SerialNumber"] as? String
                let id = address ?? serial.map { "serial:\($0)" } ?? "name:\(name.lowercased())"
                devices.append(.init(id: id, address: address, name: name,
                                     symbol: symbol(for: name), levels: [.init(label: "Battery", percent: charge)]))
            }
            for child in entry["IORegistryEntryChildren"] as? [[String: Any]] ?? [] {
                visit(child, name: name, transport: transport, address: address)
            }
        }
        for entry in entries { visit(entry, name: nil, transport: nil, address: nil) }
        return devices
    }

    private static func percent(_ value: Any?) -> Int? {
        let number: Int?
        if let value = value as? String {
            let text = value.replacingOccurrences(of: "%", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            number = Int(text)
        } else {
            number = value as? Int
        }
        return number.flatMap { (0...100).contains($0) ? $0 : nil }
    }

    private static func symbol(for description: String, earbuds: Bool = false) -> String {
        let name = description.lowercased()
        if name.contains("airpods max") { return "airpodsmax" }
        if name.contains("airpods pro") { return "airpodspro" }
        if earbuds || name.contains("airpods") { return "earbuds" }
        if name.contains("trackpad") { return "trackpad" }
        if name.contains("mouse") { return "computermouse" }
        if name.contains("keyboard") { return "keyboard" }
        if name.contains("headphone") || name.contains("headset") { return "headphones" }
        if name.contains("controller") { return "gamecontroller" }
        return "battery.75percent"
    }
}
