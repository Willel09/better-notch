import CoreLocation
import EventKit
import Foundation

/// Public EventKit metadata that can be copied into a restored reminder.
struct TasksReminderDetails: Codable, Sendable {
    private let notes: String?
    private let url: URL?
    private let location: String?
    private let timeZone: TimeZone?
    private let priority: Int
    private let start: DateComponents?
    private let completionDate: Date?
    private let alarms: [Alarm]?
    private let rules: [Rule]?

    init(_ reminder: EKReminder) {
        notes = reminder.notes
        url = reminder.url
        location = reminder.location
        timeZone = reminder.timeZone
        priority = reminder.priority
        start = reminder.startDateComponents
        completionDate = reminder.completionDate
        alarms = reminder.alarms?.map(Alarm.init)
        rules = reminder.recurrenceRules?.map(Rule.init)
    }

    func apply(to reminder: EKReminder) {
        reminder.notes = notes
        reminder.url = url
        reminder.location = location
        reminder.timeZone = timeZone
        reminder.priority = priority
        reminder.startDateComponents = start
        if let completionDate { reminder.completionDate = completionDate }
        reminder.alarms = alarms?.map(\.eventKitAlarm)
        reminder.recurrenceRules = rules?.compactMap(\.eventKitRule)
    }

    private struct Alarm: Codable, Sendable {
        let absoluteDate: Date?
        let relativeOffset: TimeInterval
        let proximity: Int
        let email: String?
        let sound: String?
        let location: Location?

        init(_ alarm: EKAlarm) {
            absoluteDate = alarm.absoluteDate
            relativeOffset = alarm.relativeOffset
            proximity = alarm.proximity.rawValue
            email = alarm.emailAddress
            sound = alarm.soundName
            location = alarm.structuredLocation.map(Location.init)
        }

        var eventKitAlarm: EKAlarm {
            let alarm = absoluteDate.map { EKAlarm(absoluteDate: $0) } ?? EKAlarm(relativeOffset: relativeOffset)
            alarm.proximity = EKAlarmProximity(rawValue: proximity) ?? .none
            alarm.emailAddress = email
            alarm.soundName = sound
            alarm.structuredLocation = location?.eventKitLocation
            return alarm
        }
    }

    private struct Location: Codable, Sendable {
        let title: String?
        let latitude: Double?
        let longitude: Double?
        let radius: Double

        init(_ location: EKStructuredLocation) {
            title = location.title
            latitude = location.geoLocation?.coordinate.latitude
            longitude = location.geoLocation?.coordinate.longitude
            radius = location.radius
        }

        var eventKitLocation: EKStructuredLocation {
            let location = EKStructuredLocation(title: title ?? "")
            if let latitude, let longitude { location.geoLocation = CLLocation(latitude: latitude, longitude: longitude) }
            location.radius = radius
            return location
        }
    }

    private struct Rule: Codable, Sendable {
        struct Weekday: Codable, Sendable {
            let day: Int
            let week: Int
        }

        let frequency: Int
        let interval: Int
        let weekdays: [Weekday]?
        let monthDays: [Int]?
        let months: [Int]?
        let yearWeeks: [Int]?
        let yearDays: [Int]?
        let positions: [Int]?
        let endDate: Date?
        let count: Int?

        init(_ rule: EKRecurrenceRule) {
            frequency = rule.frequency.rawValue
            interval = rule.interval
            weekdays = rule.daysOfTheWeek?.map { Weekday(day: $0.dayOfTheWeek.rawValue, week: $0.weekNumber) }
            monthDays = rule.daysOfTheMonth?.map(\.intValue)
            months = rule.monthsOfTheYear?.map(\.intValue)
            yearWeeks = rule.weeksOfTheYear?.map(\.intValue)
            yearDays = rule.daysOfTheYear?.map(\.intValue)
            positions = rule.setPositions?.map(\.intValue)
            endDate = rule.recurrenceEnd?.endDate
            count = rule.recurrenceEnd?.occurrenceCount
        }

        var eventKitRule: EKRecurrenceRule? {
            guard let frequency = EKRecurrenceFrequency(rawValue: frequency), interval > 0 else { return nil }
            let days = weekdays?.compactMap { value -> EKRecurrenceDayOfWeek? in
                guard let day = EKWeekday(rawValue: value.day) else { return nil }
                return EKRecurrenceDayOfWeek(day, weekNumber: value.week)
            }
            let end = endDate.map { EKRecurrenceEnd(end: $0) }
                ?? count.flatMap { $0 > 0 ? EKRecurrenceEnd(occurrenceCount: $0) : nil }
            return EKRecurrenceRule(recurrenceWith: frequency, interval: interval,
                                    daysOfTheWeek: days, daysOfTheMonth: monthDays?.map(NSNumber.init(value:)),
                                    monthsOfTheYear: months?.map(NSNumber.init(value:)),
                                    weeksOfTheYear: yearWeeks?.map(NSNumber.init(value:)),
                                    daysOfTheYear: yearDays?.map(NSNumber.init(value:)),
                                    setPositions: positions?.map(NSNumber.init(value:)), end: end)
        }
    }
}
