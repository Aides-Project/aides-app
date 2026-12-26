import AidesCore
import Foundation

struct AnalyticsChoice: Identifiable, Equatable {
    let page: ComponentJSON
    let connector: ComponentJSON
    let resource: String
    let label: String
    let accountExpiry: Int?
    var id: String { (page["id"]?.stringValue ?? "") + "/" + resource }
    var source: String { connector["entry"]?.stringValue ?? "" }
    var selection: ComponentJSON {
        .object(["binding": page["id"] ?? .null, "version": page["version"] ?? .null, "resource": .string(resource)])
    }
}

/// Never trust a longer server timeout over a page or source selected on
/// this client. Keep the deadline with the display through the final render.
struct AnalyticsComparisonDisplay {
    private let value: ComponentJSON
    let expires: Date

    init?(_ reply: ComponentJSON, selected: [AnalyticsChoice], now: Date = .now) {
        guard let columns = reply["columns"]?.objectValue, !columns.isEmpty,
              columns.count == selected.count else { return nil }
        var deadline = now.addingTimeInterval(300)
        var accepted = 0
        for (source, row) in columns {
            guard ["ga4", "searchconsole"].contains(source),
                  let choice = selected.first(where: { $0.source == source }),
                  let status = row["status"]?.stringValue else { return nil }
            // A failure with stale fields must never fall through to the
            // authorized-data branch, even if the original binding still matches.
            if ["denied", "offline", "rateLimited", "unavailable", "invalid"].contains(status) {
                guard row.objectValue?.count == 1 else { return nil }
                continue
            }
            guard Self.matches(row, choice: choice), Self.measurements(row, status: status) else { return nil }
            accepted += 1
            for binding in [choice.page, choice.connector] {
                if let limit = binding["expires"] {
                    guard let seconds = limit.intValue else { return nil }
                    deadline = min(deadline, Date(timeIntervalSince1970: Double(seconds)))
                }
            }
            if let account = choice.accountExpiry {
                deadline = min(deadline, Date(timeIntervalSince1970: Double(account)))
            }
        }
        if accepted > 0 {
            guard reply.objectValue?.count == 4, let domain = reply["domain"]?.stringValue,
                  domain == "unverified" || (accepted == 2 && ["consistent", "mismatch"].contains(domain)),
                  let seconds = reply["expires"]?.intValue else { return nil }
            let partial = columns.values.contains { $0["status"] != .string("ok") }
            let coverage = domain == "mismatch" ? "mismatch" : partial ? "partial" : accepted == 1 ? "single" : "ok"
            guard reply["status"] == .string(coverage) else { return nil }
            deadline = min(deadline, Date(timeIntervalSince1970: Double(seconds)))
            value = reply
        } else {
            guard reply.objectValue?.count == 2, reply["status"] == .string("unavailable") else { return nil }
            value = .object(["status": .string("unavailable"), "columns": .object(columns)])
        }
        guard deadline > now else { return nil }
        expires = deadline
    }

    private static let flags = ["sampled", "thresholded", "otherRow", "stale", "truncated", "incomplete"]
    private static let fields: Set<String> = Set(flags).union([
        "source", "binding", "pageVersion", "connectorVersion", "resource", "status", "snapshot", "packageVersion",
        "previousStart", "previousEnd", "currentStart", "currentEnd", "unit", "timeZone", "fetched",
        "current", "previous", "delta", "change", "zeroBaseline"
    ])

    private static func matches(_ row: ComponentJSON, choice: AnalyticsChoice) -> Bool {
        let ga = choice.source == "ga4"
        guard let values = row.objectValue, fields.isSuperset(of: values.keys),
              row["source"] == .string(choice.source), row["binding"]?.stringValue?.isEmpty == false,
              row["binding"] == choice.page["id"], row["pageVersion"]?.intValue != nil,
              row["pageVersion"] == choice.page["version"], row["connectorVersion"]?.intValue != nil,
              row["connectorVersion"] == choice.connector["version"],
              row["resource"]?.stringValue?.utf8.elementsEqual(choice.resource.utf8) == true,
              row["packageVersion"]?.stringValue?.isEmpty == false,
              UUID(uuidString: row["snapshot"]?.stringValue ?? "") != nil,
              row["unit"] == .string(ga ? "sessions" : "clicks"),
              let zone = row["timeZone"]?.stringValue, TimeZone(identifier: zone) != nil,
              ga || zone == "America/Los_Angeles",
              let fetched = row["fetched"]?.stringValue, fetched.utf8.count <= 40,
              ["previousStart", "previousEnd", "currentStart", "currentEnd"].allSatisfy({
                  row[$0]?.stringValue?.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil
              }) else { return false }
        let formatter = ISO8601DateFormatter()
        if formatter.date(from: fetched) != nil { return true }
        formatter.formatOptions.insert(.withFractionalSeconds)
        return formatter.date(from: fetched) != nil
    }

    private static func measurements(_ row: ComponentJSON, status: String) -> Bool {
        for key in ["previous", "current"] where row[key] != nil {
            guard let value = row[key]?.intValue, (0...9_007_199_254_740_991).contains(value) else { return false }
        }
        for key in flags where row[key] != nil {
            guard status != "ok", row[key] == .bool(true) else { return false }
        }
        switch status {
        case "ok":
            guard let previous = row["previous"]?.intValue, let current = row["current"]?.intValue,
                  row["delta"]?.intValue == current - previous else { return false }
            if previous == 0 { return row["change"] == nil && row["zeroBaseline"] == .bool(true) }
            return row["zeroBaseline"] == nil && row["change"] == .number(Double(current - previous) / Double(previous))
        case "partial", "empty":
            let measured = row["previous"] != nil || row["current"] != nil
            return measured == (status == "partial") && row["delta"] == nil &&
                row["change"] == nil && row["zeroBaseline"] == nil
        default:
            return false
        }
    }

    func visible(at now: Date) -> ComponentJSON? {
        now < expires ? value : nil
    }
}
