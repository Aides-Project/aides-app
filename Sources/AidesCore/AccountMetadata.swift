import Foundation

/// Estimated dates are civil dates, not instants and never credential lifetimes.
/// UTC is used only as a stable calendar for the date picker and day arithmetic.
public struct AccountExpiryDay: Equatable, Sendable {
    public let value: String
    public let pickerDate: Date

    private static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }

    public init?(_ value: String) {
        guard value.utf8.count == 10, value.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil else { return nil }
        let parts = value.split(separator: "-").compactMap { Int($0) }
        let components = DateComponents(year: parts[0], month: parts[1], day: parts[2])
        guard parts[0] > 0, let date = Self.calendar.date(from: components),
              Self.calendar.dateComponents([.year, .month, .day], from: date) == components else { return nil }
        self.value = value
        pickerDate = date
    }

    public static func day(_ date: Date, in timeZone: TimeZone) -> String {
        var calendar = self.calendar
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    public func daysRemaining(now: Date, in timeZone: TimeZone) -> Int? {
        guard let today = Self(Self.day(now, in: timeZone)) else { return nil }
        return Self.calendar.dateComponents([.day], from: today.pickerDate, to: pickerDate).day
    }

    public func reminderDue(now: Date, in timeZone: TimeZone) -> Bool {
        guard let days = daysRemaining(now: now, in: timeZone) else { return false }
        return (0...7).contains(days)
    }
}

public enum AccountDisplayName {
    public static func validated(_ input: String) -> String? {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 512, name.count <= 120,
              !name.unicodeScalars.contains(where: {
                  $0.properties.isBidiControl || $0.properties.generalCategory == .control ||
                      CharacterSet.newlines.contains($0)
              }), name.unicodeScalars.contains(where: {
                  !$0.properties.isDefaultIgnorableCodePoint && !$0.properties.isWhitespace
              }) else { return nil }
        return name
    }
}
