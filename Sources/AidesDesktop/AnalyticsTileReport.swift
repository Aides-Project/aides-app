import AidesCore
import Foundation

/// A widget reads exactly one top-level total per period. A detail row,
/// another site's total, or a differently filtered series is never a proxy.
struct AnalyticsTileReport: Equatable {
    struct Period: Equatable {
        let start, end: String
        let count: Int?
    }

    let previous, current: Period
    let zone: String
    let fetched: Date
    let partial, sampled, thresholded, otherRow: Bool

    var delta: Int? {
        guard !partial, let a = previous.count, let b = current.count else { return nil }
        return b - a
    }

    var relativeChange: Double? {
        guard let delta, let baseline = previous.count, baseline > 0 else { return nil }
        return Double(delta) / Double(baseline)
    }

    init?(_ data: ComponentJSON, source: String, resource: String, days: Int) {
        let ga = source == "ga4"
        let zone = data.text("timeZone")
        guard ga || source == "searchconsole", [7, 14, 28].contains(days),
              data.text("source") == source, data["resource"]?.stringValue?.utf8.elementsEqual(resource.utf8) == true,
              data["items"] == .array([]), data["page"] == nil, data["next"] == nil,
              data["keyword"] == nil, data["host"] == nil, data["topRowsOnly"] == nil,
              data.text("unit") == (ga ? "sessions" : "clicks"),
              let tz = TimeZone(identifier: zone),
              let fetched = try? Date(data.text("fetched"), strategy: .iso8601),
              fetched.ISO8601Format() == data.text("fetched"),
              let partial = data["partial"]?.boolValue else { return nil }
        let flags = ["sampled", "thresholded", "otherRow"]
        if ga {
            guard data.text("traffic") == "organic", data["site"] == nil, data["dataState"] == nil,
                  flags.allSatisfy({ data[$0]?.boolValue != nil && (partial || !data.flag($0)) })
            else { return nil }
        } else {
            guard data["site"]?.stringValue?.utf8.elementsEqual(resource.utf8) == true,
                  data.text("dataState") == "final", zone == "America/Los_Angeles",
                  data["traffic"] == nil, flags.allSatisfy({ data[$0] == nil }) else { return nil }
        }

        // Resolve the exact window from the server's read instant in the
        // provider's calendar. Device locale, DST and midnight must not move it.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = tz
        func day(_ offset: Int) -> String? {
            guard let date = calendar.date(byAdding: .day, value: -(ga ? 1 : 3) - offset, to: fetched)
            else { return nil }
            let parts = calendar.dateComponents([.year, .month, .day], from: date)
            guard let y = parts.year, let m = parts.month, let d = parts.day else { return nil }
            return String(format: "%04d-%02d-%02d", y, m, d)
        }
        func period(_ name: String, offset: Int) -> Period? {
            let value = data[name]?.intValue
            guard data[name] == nil || (0...9_007_199_254_740_991).contains(value ?? -1),
                  let start = day(offset + days - 1), let end = day(offset),
                  data.text(name + "Start") == start, data.text(name + "End") == end else { return nil }
            return Period(start: start, end: end, count: value)
        }
        guard let previous = period("previous", offset: days), let current = period("current", offset: 0)
        else { return nil }
        let empty = previous.count == nil && current.count == nil
        guard partial || empty || (previous.count != nil && current.count != nil),
              data.text("status") == (partial ? "partial" : (empty ? "empty" : "ok"))
        else { return nil }
        self.previous = previous
        self.current = current
        self.zone = zone
        self.fetched = fetched
        self.partial = partial
        sampled = data.flag("sampled")
        thresholded = data.flag("thresholded")
        otherRow = data.flag("otherRow")
    }
}
