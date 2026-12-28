import Foundation

/// Resolve one wall-clock slot per civil day. Searching from a fractional
/// instant inside a fold can return its second occurrence even with .first.
package enum ScheduleWallTime {
    package static func next(_ hhmm: String, weekday: Int?, zone: TimeZone, after now: Date) -> Date? {
        let parts = hhmm.split(separator: ":")
        guard parts.count == 2, let hour = Int(parts[0]), (0..<24).contains(hour),
              let minute = Int(parts[1]), (0..<60).contains(minute),
              weekday.map({ (1...7).contains($0) }) ?? true else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        var slot = DateComponents(hour: hour, minute: minute, second: 0)
        slot.weekday = weekday
        func first(from start: Date) -> Date? {
            calendar.nextDate(after: start.addingTimeInterval(-1), matching: slot, matchingPolicy: .strict,
                              repeatedTimePolicy: .first)
        }
        guard let day = calendar.dateInterval(of: .day, for: now),
              let candidate = first(from: day.start) else { return nil }
        return candidate > now ? candidate : first(from: day.end)
    }
}
