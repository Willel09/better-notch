import Foundation

/// Shared English formatting so dates, numbers and sizes look the same whatever the system locale is.
/// The 12/24-hour preference still follows the system setting.
enum BNFormat {
    /// US English; hours follow the system's 12/24-hour clock setting.
    /// Cached; rebuilt only when the system locale or clock setting changes.
    static var locale: Locale {
        cacheLock.lock(); defer { cacheLock.unlock() }
        observeOnce()
        if let cached { return cached }
        let template = DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: .current) ?? "HH"
        let l = Locale(identifier: template.contains("a") ? "en_US" : "en_US@hours=h23")
        cached = l
        return l
    }

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cached: Locale?
    nonisolated(unsafe) private static var observer: NSObjectProtocol?

    private static func observeOnce() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: NSLocale.currentLocaleDidChangeNotification, object: nil, queue: nil) { _ in
            cacheLock.lock(); cached = nil; cacheLock.unlock()
        }
    }

    /// Human-readable byte count with "." decimals, e.g. "2.89 GB".
    static func bytes(_ count: Int64, binary: Bool = false) -> String {
        let base = binary ? 1024.0 : 1000.0
        var value = Double(max(0, count))
        let units = ["KB", "MB", "GB", "TB", "PB"]
        if value < base { return "\(Int(value)) bytes" }
        var i = -1
        while value >= base && i < units.count - 1 { value /= base; i += 1 }
        let digits = i == 0 ? 0 : (i == 1 ? 1 : 2)
        return String(format: "%.\(digits)f %@", value, units[i])
    }
}

extension Date {
    func bnFormatted(date: Date.FormatStyle.DateStyle, time: Date.FormatStyle.TimeStyle) -> String {
        formatted(Date.FormatStyle(date: date, time: time, locale: BNFormat.locale))
    }

    func bnFormatted(_ style: Date.FormatStyle) -> String {
        formatted(style.locale(BNFormat.locale))
    }
}

extension BinaryFloatingPoint {
    /// "12%" (no space, no decimals).
    var bnPercent: String {
        Double(self).formatted(.percent.precision(.fractionLength(0)).locale(BNFormat.locale))
    }
}
