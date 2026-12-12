import Foundation

/// How many distinct start/end times a sunrise or sunset ramp can have
/// across the week: one for every day, one for weekdays plus a separate one
/// for the weekend, or a fully independent time per day.
enum TimeGranularity: String, CaseIterable, Identifiable, Codable {
    case everyDay = "Every day"
    case weekdayWeekend = "Weekday / Weekend"
    case perDay = "Per day"
    var id: String { rawValue }
}

struct DayWindow: Codable, Equatable {
    var startMinutes: Int
    var endMinutes: Int
}

/// Resolves which (start, end) window applies to a given weekday under the
/// chosen granularity. Weekday keys follow `Calendar.component(.weekday:)`:
/// 1 = Sunday ... 7 = Saturday.
struct RampTimeTable: Codable, Equatable {
    var granularity: TimeGranularity = .everyDay
    var everyDay: DayWindow
    var weekday: DayWindow
    var weekend: DayWindow
    var perDay: [Int: DayWindow] = [:]

    init(startMinutes: Int, endMinutes: Int) {
        let window = DayWindow(startMinutes: startMinutes, endMinutes: endMinutes)
        everyDay = window
        weekday = window
        weekend = window
    }

    func window(for weekday: Int) -> DayWindow {
        switch granularity {
        case .everyDay: return everyDay
        case .weekdayWeekend: return (weekday == 1 || weekday == 7) ? weekend : self.weekday
        case .perDay: return perDay[weekday] ?? everyDay
        }
    }

    mutating func setWindow(_ window: DayWindow, for weekday: Int) {
        switch granularity {
        case .everyDay: everyDay = window
        case .weekdayWeekend:
            if weekday == 1 || weekday == 7 { weekend = window } else { self.weekday = window }
        case .perDay: perDay[weekday] = window
        }
    }
}
