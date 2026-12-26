import AidesCore
import Foundation

/// Compare civil dates, not instants. The source labels carry the actual
/// time zone. Two seven-day periods need not contain the same number of hours.
struct AnalyticsWindow: Sendable {
    let days: Int
    let previousStart: String
    let previousEnd: String
    let currentStart: String
    let currentEnd: String

    init?(days: Int, end: String) {
        guard [7, 14, 28].contains(days), end.utf8.count == 10 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let parts = end.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3, (2000...9999).contains(parts[0]),
              let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
        else { return nil }
        func label(_ offset: Int) -> String? {
            guard let point = calendar.date(byAdding: .day, value: offset, to: date) else { return nil }
            let fields = calendar.dateComponents([.year, .month, .day], from: point)
            return String(format: "%04d-%02d-%02d", fields.year ?? 0, fields.month ?? 0, fields.day ?? 0)
        }
        guard label(0) == end, let first = label(1 - 2 * days), let split = label(-days),
              let start = label(1 - days) else { return nil }
        self.days = days
        previousStart = first
        previousEnd = split
        currentStart = start
        currentEnd = end
    }

    enum Source: String, CaseIterable, Sendable {
        case ga4, searchconsole
        var unit: String { self == .ga4 ? "sessions" : "clicks" }
    }

    /// Never pass the adapters' detail rows, provider errors or unverified
    /// deltas through to the mixed report. Missing counts are not zero.
    func project(_ data: ComponentJSON, source: Source, resource: String) -> ComponentJSON? {
        guard data["source"] == .string(source.rawValue),
              data["resource"]?.stringValue?.utf8.elementsEqual(resource.utf8) == true,
              data["unit"] == .string(source.unit),
              let status = data["status"]?.stringValue, ["ok", "partial", "empty"].contains(status),
              let partial = data["partial"]?.boolValue,
              let zone = data["timeZone"]?.stringValue, TimeZone(identifier: zone) != nil,
              source == .ga4 ? data["traffic"] == .string("organic") : zone == "America/Los_Angeles",
              data["previousStart"] == .string(previousStart), data["previousEnd"] == .string(previousEnd),
              data["currentStart"] == .string(currentStart), data["currentEnd"] == .string(currentEnd),
              let fetched = data["fetched"]?.stringValue, Self.timestamp(fetched) != nil else { return nil }
        if source == .searchconsole {
            guard data["dataState"] == .string("final"), data["keyword"] == nil,
                  data["site"]?.stringValue?.utf8.elementsEqual(resource.utf8) == true else { return nil }
        }
        var column: [String: ComponentJSON] = [
            "source": .string(source.rawValue), "resource": .string(resource), "unit": .string(source.unit),
            "previousStart": .string(previousStart), "previousEnd": .string(previousEnd),
            "currentStart": .string(currentStart), "currentEnd": .string(currentEnd),
            "timeZone": .string(zone), "fetched": .string(fetched)
        ]
        for key in ["current", "previous"] where data[key] != nil {
            guard let value = data[key]?.intValue, (0...9_007_199_254_740_991).contains(value),
                  status != "empty" else { return nil }
            column[key] = data[key]
        }
        let flags = ["sampled", "thresholded", "otherRow", "stale", "truncated", "incomplete"]
        var incomplete = partial || status != "ok"
        for flag in flags where data[flag] == .bool(true) {
            incomplete = true
            column[flag] = .bool(true)
        }
        if let previous = column["previous"]?.intValue, let current = column["current"]?.intValue {
            // Rates with a zero denominator are undefined. Suppressed or
            // truncated periods must never produce a precise trend either.
            if !incomplete {
                column["delta"] = .number(Double(current - previous))
                if previous > 0 { column["change"] = .number(Double(current - previous) / Double(previous)) }
                else { column["zeroBaseline"] = .bool(true) }
            }
        } else { incomplete = true }
        let empty = column["previous"] == nil && column["current"] == nil
        column["status"] = .string(empty ? "empty" : incomplete ? "partial" : "ok")
        return .object(column)
    }

    private static func timestamp(_ label: String) -> Date? {
        guard label.utf8.count <= 40 else { return nil }
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: label) { return date }
        formatter.formatOptions.insert(.withFractionalSeconds)
        return formatter.date(from: label)
    }

    /// A domain property includes subdomains. A URL-prefix property is not
    /// verified merely because its host matches: its scheme and path may differ.
    static func domainStatus(host: String?, site: String?) -> String {
        guard let host = host?.lowercased(), !host.isEmpty, let site else { return "unverified" }
        if site.hasPrefix("sc-domain:") {
            let domain = String(site.dropFirst("sc-domain:".count)).lowercased()
            guard !domain.isEmpty else { return "unverified" }
            return host == domain || host.hasSuffix("." + domain) ? "consistent" : "mismatch"
        }
        guard let prefix = URLComponents(string: site), ["https", "http"].contains(prefix.scheme),
              let domain = prefix.host?.lowercased() else { return "unverified" }
        return host == domain ? "unverified" : "mismatch"
    }
}
