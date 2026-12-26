import AidesCore
import Foundation

struct SearchConsoleMetrics {
    let clicks, impressions: Int
    let ctr: Double
    let position: Double?

    init(_ row: CJ) throws {
        guard let clicks = row["clicks"]?.intValue, let impressions = row["impressions"]?.intValue,
              (0...9_007_199_254_740_991).contains(impressions), (0...impressions).contains(clicks),
              case .number(let ctr) = row["ctr"], (0...1).contains(ctr)
        else { throw ComponentAdapterError.invalid }
        if let rank = row["position"] {
            guard case .number(let value) = rank, value.isFinite, value >= 0 else { throw ComponentAdapterError.invalid }
            self.position = value
        } else {
            self.position = nil
        }
        self.clicks = clicks
        self.impressions = impressions
        self.ctr = ctr
    }

    func write(_ key: String, to fields: inout [String:CJ], caller: String) {
        fields[key] = .int(clicks)
        guard caller != "agent" else { return }
        fields[key + "Impressions"] = .int(impressions)
        fields[key + "CTR"] = .number(ctr)
        if let position { fields[key + "Position"] = .number(position) }
    }
}

extension SearchConsoleAPI {
    enum Breakdown { case total, coverage, details }

    func rows(_ site: String, from start: String, through end: String, kind: Breakdown,
              offset: Int = 0, limit: Int = 1) async throws -> [CJ] {
        let byPage = kind == .details
        var body: [String:CJ] = [
            "type": .string("web"), "dataState": .string("final"),
            "startDate": .string(start), "endDate": .string(end),
            "aggregationType": .string(byPage ? "auto" : "byProperty"),
            "rowLimit": .int(limit), "startRow": .int(offset)
        ]
        if kind == .coverage { body["dimensions"] = .array([.string("date")]) }
        if byPage { body["dimensions"] = .array([.string("date"), .string("query"), .string("page")]) }
        if kind != .coverage, let keyword = scope.keyword {
            let filter: CJ = .object(["dimension": .string("query"), "operator": .string("equals"),
                                     "expression": .string(keyword)])
            body["dimensionFilterGroups"] = .array([.object(["groupType": .string("and"), "filters": .array([filter])])])
        }
        let reply = try await get(.query(site, .object(body)))
        // Incomplete-data markers should never accompany a final-only reply.
        guard reply["metadata"] == nil || reply["metadata"] == .object([:]),
              reply["dataState"] == nil || reply["dataState"] == .string("final")
        else { throw ComponentAdapterError.unavailable }
        guard let rows = (reply["rows"] ?? .array([])).arrayValue, rows.count <= limit,
              reply["responseAggregationType"] == .string(byPage ? "byPage" : "byProperty") ||
                (rows.isEmpty && reply["responseAggregationType"] == nil)
        else { throw ComponentAdapterError.invalid }
        return rows
    }

    private func total(_ site: String, from start: String, through end: String) async throws -> SearchConsoleMetrics? {
        guard let row = try await rows(site, from: start, through: end, kind: .total).first else { return nil }
        guard row["keys"] == nil || row["keys"] == .array([]) else { throw ComponentAdapterError.invalid }
        return try SearchConsoleMetrics(row)
    }

    /// Google omits days without published data. An unfiltered date-only
    /// query detects gaps without treating an absent day as zero clicks.
    private func coverage(_ site: String, _ window: SearchConsoleWindow) async throws -> Int {
        let result = try await rows(site, from: window.previousStart, through: window.currentEnd,
                                    kind: .coverage, limit: 2 * scope.days)
        var dates = Set<String>()
        for row in result {
            guard let keys = row["keys"]?.arrayValue, keys.count == 1, let date = keys[0].stringValue,
                  (window.previousStart...window.currentEnd).contains(date), dates.insert(date).inserted
            else { throw ComponentAdapterError.invalid }
            _ = try SearchConsoleWindow.parse(date)
            _ = try SearchConsoleMetrics(row)
        }
        return dates.count
    }

    /// These two independently fetched property totals, never a sum over
    /// keyword/page rows, drive the comparison and any derived changes.
    func report(_ site: String, _ window: SearchConsoleWindow) async throws -> [String:CJ] {
        let previous = try await total(site, from: window.previousStart, through: window.previousEnd)
        let current = try await total(site, from: window.currentStart, through: window.currentEnd)
        let empty = previous == nil && current == nil
        let covered = empty ? 0 : try await coverage(site, window)
        let partial = !empty && (previous == nil || current == nil || covered < scope.days * 2)
        var result: [String:CJ] = [
            "timeZone": .string(SearchConsoleWindow.zone), "unit": .string("clicks"), "dataState": .string("final"),
            "previousStart": .string(window.previousStart), "previousEnd": .string(window.previousEnd),
            "currentStart": .string(window.currentStart), "currentEnd": .string(window.currentEnd),
            "status": .string(empty ? "empty" : (partial ? "partial" : "ok")), "partial": .bool(partial)
        ]
        if scope.caller != "agent" {
            result["site"] = .string(site)
            result["resource"] = .string(site)
        }
        previous?.write("previous", to: &result, caller: scope.caller)
        current?.write("current", to: &result, caller: scope.caller)
        if !partial, let previous, let current {
            let delta = current.clicks - previous.clicks
            result["delta"] = .int(delta)
            if previous.clicks > 0 { result["changePercent"] = .number(Double(delta) * 100 / Double(previous.clicks)) }
        }
        return result
    }
}
