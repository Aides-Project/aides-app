import AidesCore
import Foundation

/// Adapt validated cloud rows for the week widget without translating their
/// clocks into a device zone. Dates, offsets and provider zone stay in details.
enum CalendarWidgetInterval {
    static func project(_ result: CJ, caller: String, operation: CJ) throws -> CJ {
        guard caller == "widget", operation["id"] == .string("events"),
              operation["output"]?["properties"]?["items"]?["items"]?["properties"]?["interval"]?["type"] == .string("string")
        else { return result }
        guard var page = result.objectValue, let items = result["items"]?.arrayValue else {
            throw ComponentAdapterError.invalid
        }
        page["items"] = .array(try items.map { item -> CJ in
            guard var row = item.objectValue, let allDay = item["allDay"]?.boolValue else {
                throw ComponentAdapterError.invalid
            }
            row["interval"] = .string(try summary(item.field("start"), item.field("end"), allDay: allDay))
            return .object(row)
        })
        return .object(page)
    }

    static func summary(_ start: String, _ end: String, allDay: Bool) throws -> String {
        if allDay {
            // The API's end is exclusive. Show only occupied civil dates. UTC
            // arithmetic here never passes through a daylight-saving transition.
            let parser = ISO8601DateFormatter()
            parser.formatOptions = [.withFullDate]
            parser.timeZone = TimeZone(secondsFromGMT: 0)
            guard let date = parser.date(from: end) else { throw ComponentAdapterError.invalid }
            let last = parser.string(from: date.addingTimeInterval(-86400))
            return start == last ? start : start + "\n→ " + last
        }
        let first = try Clock(start), last = try Clock(end)
        if first.day == last.day {
            if first.zone == last.zone {
                return first.day + "\n" + first.time + "–" + last.time + " " + first.zone
            }
            return first.day + "\n" + first.stamp + "\n→ " + last.stamp
        }
        if first.zone == last.zone {
            return first.zone + "\n" + first.day + " " + first.time + "\n→ " + last.day + " " + last.time
        }
        let firstYear = String(first.day.prefix(4)), lastYear = String(last.day.prefix(4))
        let years = firstYear == lastYear ? firstYear : firstYear + " → " + lastYear
        return years + "\n" + first.shortDateStamp + "\n" + last.shortDateStamp
    }

    private struct Clock {
        let day, time, zone: String
        var stamp: String { time + " " + zone }

        var shortDateStamp: String {
            String(day.suffix(5)) + " " + time + " " + offset
        }
        private let offset: String

        init(_ raw: String) throws {
            guard let match = raw.wholeMatch(of: /([0-9]{4}-[0-9]{2}-[0-9]{2})T([0-9]{2}:[0-9]{2})(:[0-9]{2}(?:\.[0-9]{1,9})?)(Z|[+-][0-9]{2}:[0-9]{2})/) else {
                throw ComponentAdapterError.invalid
            }
            day = String(match.1)
            let omitSeconds = match.3.allSatisfy { $0 == ":" || $0 == "." || $0 == "0" }
            time = String(match.2) + (omitSeconds ? "" : String(match.3))
            offset = String(match.4)
            switch offset {
            case "Z", "+00:00": zone = "UTC"
            case "-00:00": zone = offset // Unknown local offset in RFC 3339.
            default:
                let short = offset.hasSuffix(":00") ? String(offset.prefix(3)) : offset
                zone = "UTC" + short.replacingOccurrences(of: "-", with: "−")
            }
        }
    }
}
