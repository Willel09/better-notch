import Darwin
import Foundation
import IOKit
import IOKit.ps

struct SystemSample {
    struct Memory {
        let used: Int64
        let wired: Int64
        let compressed: Int64
        let total: Int64
        let pressure: String?
        var fraction: Double { Double(used) / Double(total) }
    }

    struct Disk {
        let free: Int64
        let total: Int64
        var fraction: Double { 1 - Double(free) / Double(total) }
    }

    struct Network {
        let download: Double
        let upload: Double
    }

    struct Battery {
        let fraction: Double
        let status: String
        let minutes: Int?
        let cycles: Int?
        let health: Double?
        let onAC: Bool
        let charging: Bool
    }

    struct ProcessUsage {
        let name: String
        let cpu: Double
    }

    struct Swap {
        let used: Int64
        let total: Int64
    }

    struct DiskIO {
        let read: Double   // bytes/s
        let write: Double
    }

    var time: TimeInterval = 0
    var cpu: Double?
    var cpuUser: Double?
    var cpuSystem: Double?
    var cores: [Double] = []
    var load1: Double?
    var swap: Swap?
    var diskIO: DiskIO?
    var memory: Memory?
    var disk: Disk?
    var network: Network?
    var battery: Battery?
    var processes: [ProcessUsage] = []
}

/// One instance per enable cycle, used only on the module's serial sampling queue.
final class SystemSampler: @unchecked Sendable {
    private struct InterfaceCounters {
        let received: UInt32
        let sent: UInt32
    }

    private var previousCPU: [UInt32]?
    private var previousInterfaces: [String: InterfaceCounters]?
    private var previousNetworkTime: TimeInterval?
    private var processSampleTime = -Double.infinity
    private var processes: [SystemSample.ProcessUsage] = []
    private var batteryDetailsTime = -Double.infinity
    private var cycles: Int?
    private var health: Double?
    private var previousPhysical: [String: InterfaceCounters] = [:]
    private(set) var sessionNetwork: (received: UInt64, sent: UInt64) = (0, 0)

    func sample(showProcesses: Bool) -> SystemSample {
        let now = ProcessInfo.processInfo.systemUptime
        if showProcesses && now - processSampleTime >= 3 {
            processSampleTime = now
            processes = topProcesses()
        }
        var result = SystemSample(time: now, cpu: cpuUsage(), memory: memoryUsage(), disk: diskUsage(),
                                  network: networkUsage(at: now), battery: batteryStatus(at: now),
                                  processes: showProcesses ? processes : [])
        result.cpuUser = lastUser
        result.cpuSystem = lastSystem
        result.cores = lastCores
        var load = [Double](repeating: 0, count: 3)
        result.load1 = getloadavg(&load, 3) > 0 ? load[0] : nil
        result.swap = swapUsage()
        result.diskIO = diskIOUsage(at: now)
        return result
    }

    private var lastUser: Double?
    private var lastSystem: Double?
    private var lastCores: [Double] = []
    private var previousIO: (read: UInt64, write: UInt64)?
    private var previousIOTime: TimeInterval?

    private func swapUsage() -> SystemSample.Swap? {
        var usage = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        guard sysctlbyname("vm.swapusage", &usage, &size, nil, 0) == 0 else { return nil }
        return .init(used: Int64(usage.xsu_used), total: Int64(usage.xsu_total))
    }

    private func diskIOUsage(at time: TimeInterval) -> SystemSample.DiskIO? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"), &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var read: UInt64 = 0
        var write: UInt64 = 0
        var found = false
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let raw = IORegistryEntryCreateCFProperty(service, "Statistics" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue(),
                  let stats = raw as? [String: Any] else { continue }
            found = true
            read += (stats["Bytes (Read)"] as? NSNumber)?.uint64Value ?? 0
            write += (stats["Bytes (Write)"] as? NSNumber)?.uint64Value ?? 0
        }
        guard found else { return nil }
        defer { previousIO = (read, write); previousIOTime = time }
        guard let previousIO, let previousIOTime, time - previousIOTime >= 0.1,
              read >= previousIO.read, write >= previousIO.write else { return nil }
        let dt = time - previousIOTime
        return .init(read: Double(read - previousIO.read) / dt, write: Double(write - previousIO.write) / dt)
    }

    private func cpuUsage() -> Double? {
        var cpuCount: natural_t = 0
        var count: mach_msg_type_number_t = 0
        var info: processor_info_array_t?
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        guard host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &cpuCount, &info, &count) == KERN_SUCCESS,
              let info else {
            previousCPU = nil
            return nil
        }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: info)),
                          vm_size_t(Int(count) * MemoryLayout<integer_t>.stride))
        }

        let ticks = (0..<Int(count)).map { UInt32(bitPattern: info[$0]) }
        let previous = previousCPU
        previousCPU = ticks
        let states = Int(CPU_STATE_MAX)
        guard let previous, previous.count == ticks.count, ticks.count == Int(cpuCount) * states else { return nil }
        var total: UInt64 = 0
        var idle: UInt64 = 0
        var user: UInt64 = 0
        var system: UInt64 = 0
        var perCoreTotal = [UInt64](repeating: 0, count: Int(cpuCount))
        var perCoreIdle = [UInt64](repeating: 0, count: Int(cpuCount))
        for index in ticks.indices {
            let delta = UInt64(ticks[index] &- previous[index])
            total += delta
            let core = index / states
            perCoreTotal[core] += delta
            switch index % states {
            case Int(CPU_STATE_IDLE): idle += delta; perCoreIdle[core] += delta
            case Int(CPU_STATE_USER), Int(CPU_STATE_NICE): user += delta
            case Int(CPU_STATE_SYSTEM): system += delta
            default: break
            }
        }
        lastCores = (0..<Int(cpuCount)).map { perCoreTotal[$0] > 0 ? Double(perCoreTotal[$0] - perCoreIdle[$0]) / Double(perCoreTotal[$0]) : 0 }
        lastUser = total > 0 ? Double(user) / Double(total) : nil
        lastSystem = total > 0 ? Double(system) / Double(total) : nil
        return total > 0 ? Double(total - idle) / Double(total) : nil
    }

    private func memoryUsage() -> SystemSample.Memory? {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: stats) / MemoryLayout<integer_t>.stride)
        let capacity = Int(count)
        let result = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let page = Int64(getpagesize())
        let total = Int64(ProcessInfo.processInfo.physicalMemory)
        let wired = Int64(stats.wire_count) * page
        let compressed = Int64(stats.compressor_page_count) * page
        // Internal pages exclude the file cache; purgeable pages are readily reclaimable.
        let appPages = max(0, Int64(stats.internal_page_count) - Int64(stats.purgeable_count))
        return .init(used: min(total, appPages * page + wired + compressed),
                     wired: wired, compressed: compressed, total: total, pressure: memoryPressure())
    }

    private func memoryPressure() -> String? {
        var level: UInt32 = 0
        var size = MemoryLayout.size(ofValue: level)
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else { return nil }
        switch DispatchSource.MemoryPressureEvent(rawValue: UInt(level)) {
        case .normal: return "Normal"
        case .warning: return "Warning"
        case .critical: return "Critical"
        default: return nil
        }
    }

    private func diskUsage() -> SystemSample.Disk? {
        let volume = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        guard let values = try? volume.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeTotalCapacityKey]),
              let free = values.volumeAvailableCapacity, let total = values.volumeTotalCapacity, total > 0 else {
            return nil
        }
        return .init(free: Int64(min(total, max(0, free))), total: Int64(total))
    }

    private func networkUsage(at time: TimeInterval) -> SystemSample.Network? {
        let previous = previousInterfaces
        let previousTime = previousNetworkTime
        previousNetworkTime = time
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else {
            previousInterfaces = nil
            return nil
        }
        defer { freeifaddrs(first) }
        var interfaces: [String: InterfaceCounters] = [:]
        var physical: [String: InterfaceCounters] = [:]
        var entry: UnsafeMutablePointer<ifaddrs>? = first
        while let current = entry?.pointee {
            entry = current.ifa_next
            guard current.ifa_addr?.pointee.sa_family == UInt8(AF_LINK),
                  current.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
                  let data = current.ifa_data?.assumingMemoryBound(to: if_data.self).pointee else { continue }
            let isUp = current.ifa_flags & UInt32(IFF_UP) != 0 && current.ifa_flags & UInt32(IFF_POINTOPOINT) == 0
            let name = String(cString: current.ifa_name)
            let counters = InterfaceCounters(received: data.ifi_ibytes, sent: data.ifi_obytes)
            if name.hasPrefix("en") || name.hasPrefix("pdp_ip") {
                physical[name] = counters
                if let prior = previousPhysical[name] {
                    sessionNetwork.received += UInt64(byteDelta(counters.received, since: prior.received))
                    sessionNetwork.sent += UInt64(byteDelta(counters.sent, since: prior.sent))
                }
            }
            guard isUp, !name.hasPrefix("bridge") else { continue } // Member interfaces already count these bytes.
            interfaces[name] = counters
        }
        previousPhysical = physical
        previousInterfaces = interfaces
        guard let previous, let previousTime, time - previousTime >= 0.1, time - previousTime <= 30 else { return nil }
        var received: UInt64 = 0
        var sent: UInt64 = 0
        for (name, current) in interfaces {
            guard let prior = previous[name] else { continue }
            received += UInt64(byteDelta(current.received, since: prior.received))
            sent += UInt64(byteDelta(current.sent, since: prior.sent))
        }
        return .init(download: Double(received) / (time - previousTime), upload: Double(sent) / (time - previousTime))
    }

    private func byteDelta(_ current: UInt32, since previous: UInt32) -> UInt32 {
        if current >= previous { return current - previous }
        // A reset on reconnection is more likely unless the counter was near wraparound.
        return previous >= 0xF000_0000 && current <= 0x0FFF_FFFF ? current &- previous : 0
    }

    private func batteryStatus(at now: TimeInterval) -> SystemSample.Battery? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for source in sources {
            guard let values = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  (values[kIOPSTypeKey] as? String == kIOPSInternalBatteryType ||
                   values[kIOPSTransportTypeKey] as? String == kIOPSInternalType),
                  let current = values[kIOPSCurrentCapacityKey] as? Int,
                  let maximum = values[kIOPSMaxCapacityKey] as? Int, maximum > 0 else { continue }
            let fraction = min(1, max(0, Double(current) / Double(maximum)))
            let charging = values[kIOPSIsChargingKey] as? Bool == true
            let onAC = values[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue
            let status = charging ? "Charging" : onAC ? (fraction >= 1 ? "Charged" : "Plugged in") : "On battery"
            let estimate = values[charging ? kIOPSTimeToFullChargeKey : kIOPSTimeToEmptyKey] as? Int
            let minutes = (charging || !onAC) ? estimate.flatMap { $0 > 0 && $0 < 65_535 ? $0 : nil } : nil
            if now - batteryDetailsTime >= 60 {
                batteryDetailsTime = now
                let registry = smartBatteryProperties()
                let design = registry["DesignCapacity"] as? Int
                let full = registry["NominalChargeCapacity"] as? Int ?? registry["AppleRawMaxCapacity"] as? Int
                cycles = registry["CycleCount"] as? Int
                health = if let design, let full, design > 0, full > 0 {
                    min(1, Double(full) / Double(design))
                } else {
                    nil
                }
            }
            return .init(fraction: fraction, status: status, minutes: minutes,
                         cycles: cycles, health: health, onAC: onAC, charging: charging)
        }
        return nil
    }

    private func smartBatteryProperties() -> [String: Any] {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != IO_OBJECT_NULL else { return [:] }
        defer { IOObjectRelease(service) }
        var properties: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &properties, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let properties else { return [:] }
        return properties.takeRetainedValue() as? [String: Any] ?? [:]
    }

    private func topProcesses() -> [SystemSample.ProcessUsage] {
        let result = Shell.run("/bin/ps", ["-Aceo", "pcpu,comm", "-r"], env: ["LC_ALL": "C"])
        guard result.status == 0 else { return [] }
        return Array(result.out.split(whereSeparator: \.isNewline).dropFirst().lazy.compactMap { line in
            let fields = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard fields.count == 2, let cpu = Double(fields[0]) else { return nil }
            return SystemSample.ProcessUsage(name: String(fields[1]), cpu: cpu)
        }.prefix(5))
    }
}
