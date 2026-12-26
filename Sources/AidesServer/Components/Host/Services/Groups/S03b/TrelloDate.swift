import Foundation

enum TrelloDate {
    static func instant(_ text: String) -> Date? {
        guard text.wholeMatch(of:#/[0-9]{4}-[0-9]{2}-[0-9]{2}T(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](?:\.[0-9]{1,3})?(?:Z|[+-](?:0[0-9]|1[0-4]):[0-5][0-9])/#) != nil,
              valid(String(text.prefix(10))) else { return nil }
        return try? Date.ISO8601FormatStyle(includingFractionalSeconds:text.contains(".")).parse(text)
    }

    static func valid(_ day: String) -> Bool {
        guard day.wholeMatch(of:/[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil else { return false }
        let format = Date.ISO8601FormatStyle().year().month().day()
        guard let date = try? format.parse(day) else { return false }
        return format.format(date) == day
    }

    static func day(_ date: Date, zone: TimeZone) -> String {
        Date.ISO8601FormatStyle(timeZone:zone).year().month().day().format(date)
    }
}
