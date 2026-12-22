import Foundation
import SwiftUI

// MARK: - Slots & profiles

enum DashSlotKind: String, Codable, CaseIterable, Identifiable {
    case auto, module, launcher, actions, quote, clock, progress, calculator, events, empty
    var id: String { rawValue }
    var title: String {
        switch self {
        case .auto: "Automatic"
        case .module: "Feature widget"
        case .launcher: "Launcher"
        case .actions: "Shortcuts"
        case .quote: "Quote"
        case .clock: "Date & clock"
        case .progress: "Day progress"
        case .calculator: "Calculator"
        case .events: "Today's events"
        case .empty: "Empty"
        }
    }
    var symbol: String {
        switch self {
        case .auto: "wand.and.stars"
        case .module: "square.grid.2x2"
        case .launcher: "square.grid.3x3.fill"
        case .actions: "bolt.fill"
        case .quote: "quote.opening"
        case .clock: "clock.fill"
        case .progress: "sun.horizon.fill"
        case .calculator: "plus.forwardslash.minus"
        case .events: "calendar"
        case .empty: "square.dashed"
        }
    }
}

struct DashSlot: Codable, Hashable {
    var kind: DashSlotKind = .auto
    /// Module id for `.module`, launcher set id for `.launcher`.
    var ref: String = ""
    /// Takes two of the four slot widths.
    var wide: Bool = false
    /// Built-in card shown instead when the `.module` widget's feature is off.
    var fallback: DashSlotKind? = nil
}

struct DashProfile: Codable, Identifiable, Hashable {
    var id: String = UUID().uuidString
    var name: String
    var symbol: String = "house.fill"
    /// Up to eight slots; the first four are row one.
    var slots: [DashSlot] = Array(repeating: DashSlot(), count: DashboardModule.maxSlots)
    var hideHeaders: Bool = false
    /// One or two rows of four slots.
    var rows: Int = 1

    init(id: String = UUID().uuidString, name: String, symbol: String = "house.fill",
         slots: [DashSlot] = Array(repeating: DashSlot(), count: DashboardModule.maxSlots), hideHeaders: Bool = false, rows: Int = 1) {
        self.id = id; self.name = name; self.symbol = symbol; self.slots = slots; self.hideHeaders = hideHeaders; self.rows = rows
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Profile"
        symbol = try c.decodeIfPresent(String.self, forKey: .symbol) ?? "house.fill"
        slots = try c.decodeIfPresent([DashSlot].self, forKey: .slots) ?? []
        hideHeaders = try c.decodeIfPresent(Bool.self, forKey: .hideHeaders) ?? false
        rows = min(2, max(1, try c.decodeIfPresent(Int.self, forKey: .rows) ?? 1))
        while slots.count < DashboardModule.maxSlots { slots.append(DashSlot()) }
    }

    /// Accent used for the profile's icon in the header chip and the profile bar.
    var tint: Color { DashProfile.tint(for: symbol) }

    static func tint(for symbol: String) -> Color {
        let s = symbol.lowercased()
        if s.contains("briefcase") || s.contains("building") { return Theme.orange }
        if s.contains("moon") || s.contains("leaf") || s.contains("brain") || s.contains("figure") { return Theme.green }
        if s.contains("person") || s.contains("heart") { return Theme.purple }
        if s.contains("chevron.left.forwardslash") || s.contains("terminal") || s.contains("hammer") || s.contains("laptop") { return Theme.blue }
        if s.contains("house") { return Theme.blue }
        if s.contains("gamecontroller") || s.contains("flame") { return Theme.red }
        let palette = [Theme.blue, Theme.orange, Theme.green, Theme.purple, Theme.yellow]
        return palette[abs(s.unicodeScalars.reduce(0) { $0 &+ Int($1.value) }) % palette.count]
    }

    /// Slots that are actually shown (not counting empties).
    var widgetCount: Int { slots.prefix(rows * DashboardModule.slotCount).filter { $0.kind != .empty }.count }
}

/// "Use profile X on these weekdays between start and end". Overnight ranges are allowed.
struct DashSchedule: Codable, Identifiable, Hashable {
    var id: String = UUID().uuidString
    var profileID: String
    /// Calendar weekdays, 1 = Sunday … 7 = Saturday.
    var weekdays: [Int] = [2, 3, 4, 5, 6]
    var start: Int = 9 * 60
    var end: Int = 17 * 60
    var enabled: Bool = true

    func matches(_ date: Date, calendar: Calendar = .current) -> Bool {
        guard enabled, start != end else { return false }
        let wd = calendar.component(.weekday, from: date)
        let minute = calendar.component(.hour, from: date) * 60 + calendar.component(.minute, from: date)
        if start < end { return weekdays.contains(wd) && minute >= start && minute < end }
        // Overnight: today from start, or yesterday's range continuing past midnight.
        let yesterday = wd == 1 ? 7 : wd - 1
        return (weekdays.contains(wd) && minute >= start) || (weekdays.contains(yesterday) && minute < end)
    }

    var summary: String {
        let names = Calendar.current.veryShortWeekdaySymbols
        let days = weekdays.sorted() == [2, 3, 4, 5, 6] ? "Weekdays"
            : weekdays.sorted() == [1, 7] ? "Weekends"
            : weekdays.count == 7 ? "Every day"
            : weekdays.sorted().map { names[$0 - 1] }.joined(separator: " ")
        return "\(days) \(Self.clock(start))–\(Self.clock(end))"
    }

    static func clock(_ m: Int) -> String { String(format: "%02d:%02d", m / 60, m % 60) }

    /// Next start/end of any enabled schedule after `now` (DST-safe), or nil when nothing is scheduled.
    static func nextBoundary(of schedules: [DashSchedule], after now: Date, calendar cal: Calendar = .current) -> Date? {
        let today = cal.startOfDay(for: now)
        var best: Date?
        for s in schedules where s.enabled && s.start != s.end {
            // Start at -1 so an overnight range that began yesterday still reports its end today.
            for dayOffset in -1...7 {
                guard let day = cal.date(byAdding: .day, value: dayOffset, to: today) else { continue }
                guard s.weekdays.contains(cal.component(.weekday, from: day)) else { continue }
                var endDay = day
                if s.end < s.start, let next = cal.date(byAdding: .day, value: 1, to: day) { endDay = next }
                for (base, m) in [(day, s.start), (endDay, s.end)] {
                    guard let date = cal.date(byAdding: .minute, value: m, to: base) else { continue }
                    if date > now, best.map({ date < $0 }) ?? true { best = date }
                }
            }
        }
        return best
    }
}

struct DashFocusRule: Codable, Identifiable, Hashable {
    var id: String = UUID().uuidString
    var focusName: String
    var profileID: String
}

// MARK: - Launcher

enum LauncherStyle: String, Codable, CaseIterable, Identifiable {
    case icons, list, pages
    var id: String { rawValue }
    var title: String {
        switch self {
        case .icons: "Icons"
        case .list: "List"
        case .pages: "Pages"
        }
    }
}

struct LauncherItem: Codable, Identifiable, Hashable {
    var id: String = UUID().uuidString
    var path: String
    var title: String? = nil
    /// Optional image file used instead of the Finder icon.
    var customIcon: String? = nil

    var displayName: String {
        if let title, !title.isEmpty { return title }
        let last = (path as NSString).lastPathComponent
        return last.hasSuffix(".app") ? (last as NSString).deletingPathExtension : last
    }
    var exists: Bool { FileManager.default.fileExists(atPath: path) }
}

struct LauncherSet: Codable, Identifiable, Hashable {
    var id: String = UUID().uuidString
    var name: String
    var style: LauncherStyle = .icons
    /// Max icons per row (up to 10 when the card is wide).
    var perRow: Int = 10
    var items: [LauncherItem] = []
}

// MARK: - Persistence

/// JSON blobs in UserDefaults so the whole configuration survives relaunches.
enum DashStore {
    static func load<T: Decodable>(_ key: String, as: T.Type) -> T? {
        guard let s = UserDefaults.standard.string(forKey: prefKey("dashboard", key)), let d = s.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(T.self, from: d)
    }

    static func save<T: Encodable>(_ value: T, _ key: String) {
        guard let d = try? JSONEncoder().encode(value), let s = String(data: d, encoding: .utf8) else { return }
        UserDefaults.standard.set(s, forKey: prefKey("dashboard", key))
    }
}
