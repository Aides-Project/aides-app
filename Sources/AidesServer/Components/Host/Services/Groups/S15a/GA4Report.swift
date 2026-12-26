import AidesCore
import Foundation

extension GA4API {
    /// The two totals are independent of the detail page. Do not estimate
    /// them from engagement rates or substitute zero for a missing period.
    func report(_ property: String) async throws -> [String:CJ] {
        let priorStart: String
        let priorEnd: String
        if let end = scope.endDate {
            // The previous period is entirely in the past even at UTC-12.
            // Check exact boundaries after learning the property time zone.
            let cutoff = try GA4Days.parse(end)
            guard (-367...1).contains(cutoff.timeIntervalSince(now) / 86400)
            else { throw ComponentAdapterError.invalid }
            let requested = try GA4Days(scope, now: cutoff.addingTimeInterval(86400), zone: .gmt)
            priorStart = requested.start
            priorEnd = requested.previousEnd
        } else {
            priorStart = "\(2 * scope.days)daysAgo"
            priorEnd = "\(scope.days + 1)daysAgo"
        }
        let prior = try await run(property, from: priorStart, through: priorEnd)
        let days = try GA4Days(scope, now: now, zone: prior.zone)
        let recent = try await run(property, from: days.middle, through: days.end)
        guard prior.zone == recent.zone else { throw ComponentAdapterError.conflict }
        let previous = try prior.total(), current = try recent.total()
        var reports = [prior, recent]
        var fields: [String:CJ] = [
            "timeZone": .string(prior.zone.identifier), "unit": .string("sessions"),
            "previousStart": .string(days.start), "previousEnd": .string(days.previousEnd),
            "currentStart": .string(days.middle), "currentEnd": .string(days.end),
            "traffic": .string(scope.organic ? "organic" : "all")
        ]
        if scope.caller != "agent", let resource = scope.resource { fields["resource"] = .string(resource) }
        if let previous { fields["previous"] = .int(previous) }
        if let current { fields["current"] = .int(current) }
        var truncated = false
        if scope.caller == "view" {
            let detail = try await run(property, from: days.start, through: days.end, detail: true)
            guard detail.zone == prior.zone else { throw ComponentAdapterError.conflict }
            reports.append(detail)
            let items = try detail.items(days, scope: scope)
            fields["items"] = .array(items)
            fields["page"] = .int(scope.page)
            let limit = GA4Scope.pageSize
            let offset = (scope.page - 1) * limit
            let ceiling = min(detail.rowCount, 100 * limit)
            truncated = detail.rowCount > ceiling || (items.isEmpty && ((previous ?? 0) > 0 || (current ?? 0) > 0))
            var pages = try offset == 0 ? ServiceOffsetWindow(limit: limit, maxPages: 100) :
                ServiceOffsetWindow(limit: limit, maxPages: 100, resuming: offset, total: ceiling)
            if try pages.advance(count: items.count, total: ceiling) { fields["next"] = .int(scope.page + 1) }
        }
        let none = previous == nil && current == nil && reports.allSatisfy { $0.rows.isEmpty }
        let partial = truncated || reports.contains(where: \.partial) || (!none && (previous == nil || current == nil))
        if !partial, let previous, let current {
            fields["delta"] = .int(current - previous)
            if previous > 0 { fields["changePercent"] = .number(Double(current - previous) * 100 / Double(previous)) }
        }
        fields["sampled"] = .bool(reports.contains(where: \.sampled))
        fields["thresholded"] = .bool(reports.contains(where: \.thresholded))
        fields["otherRow"] = .bool(reports.contains(where: \.otherRow))
        fields["partial"] = .bool(partial)
        fields["status"] = .string(partial ? "partial" : (none ? "empty" : "ok"))
        return fields
    }

    private func run(_ property: String, from start: String, through end: String,
                     detail: Bool = false) async throws -> GA4Response {
        let dimensions = detail ? ["date", "sessionSourceMedium"] : []
        let metrics = detail ? ["sessions", "engagementRate"] : ["sessions"]
        var body: [String:CJ] = [
            "dateRanges": .array([.object(["startDate": .string(start), "endDate": .string(end)])]),
            "metrics": .array(metrics.map { .object(["name": .string($0)]) }),
            "limit": .string(detail ? String(GA4Scope.pageSize) : "1"),
            "offset": .string(detail ? String(GA4Scope.pageSize * (scope.page - 1)) : "0")
        ]
        if detail {
            body["dimensions"] = .array(dimensions.map { .object(["name": .string($0)]) })
            body["orderBys"] = .array(dimensions.map {
                .object(["dimension": .object(["dimensionName": .string($0)]), "desc": .bool($0 == "date")])
            })
        }
        if scope.organic {
            body["dimensionFilter"] = .object(["filter": .object([
                "fieldName": .string("sessionSourceMedium"), "stringFilter": .object([
                    "value": .string(GA4Response.organic), "caseSensitive": .bool(true), "matchType": .string("EXACT")
                ])
            ])])
        }
        let response = try await get(.report(property, .object(body)))
        return try GA4Response(response, dimensions: dimensions, metrics: metrics)
    }
}

struct GA4Response {
    static let organic = "google / organic"
    let zone: TimeZone
    let rowCount: Int
    let rows: [CJ]
    let thresholded, sampled, otherRow, partial: Bool

    init(_ result: CJ, dimensions: [String], metrics: [String]) throws {
        let invalid = ComponentAdapterError.invalid
        guard result["kind"] == nil || result["kind"] == .string("analyticsData#runReport"),
              let info = result["metadata"], let tz = info["timeZone"]?.stringValue,
              tz.utf8.count <= 96, tz.wholeMatch(of: #/UTC|GMT|[A-Za-z]+(?:/[A-Za-z0-9_+-]+){1,2}/#) != nil,
              let zone = TimeZone(identifier: tz), let rows = (result["rows"] ?? .array([])).arrayValue,
              let count = (result["rowCount"] ?? .int(0)).intValue, count >= rows.count,
              count <= 2_147_483_647, (info["emptyReason"]?.text ?? "").isEmpty || count == 0,
              let headers = (result["dimensionHeaders"] ?? .array([])).arrayValue,
              headers.map({ $0["name"]?.text ?? "" }) == dimensions,
              let metricHeaders = result["metricHeaders"]?.arrayValue,
              metricHeaders.map({ $0["name"]?.text ?? "" }) == metrics,
              let thresholded = (info["subjectToThresholding"] ?? .bool(false)).boolValue,
              let loss = (info["dataLossFromOtherRow"] ?? .bool(false)).boolValue,
              let samples = (info["samplingMetadatas"] ?? .array([])).arrayValue,
              let reasons = (info["dataTruncationReasons"] ?? .array([])).arrayValue,
              let restrictions = (info["schemaRestrictionResponse"] ?? .object([:])).objectValue,
              let restricted = (restrictions["activeMetricRestrictions"] ?? .array([])).arrayValue
        else { throw invalid }
        guard restricted.isEmpty else { throw ComponentAdapterError.denied }
        self.zone = zone
        self.rows = rows
        self.rowCount = count
        self.sampled = !samples.isEmpty
        self.thresholded = thresholded
        self.otherRow = loss
        self.partial = thresholded || loss || !samples.isEmpty || !reasons.isEmpty
    }

    private func sessions(_ field: CJ) throws -> Int {
        guard let value = field["value"]?.stringValue,
              value.wholeMatch(of: /0|[1-9][0-9]{0,15}/) != nil, let count = Int(value),
              count <= 9_007_199_254_740_991 else { throw ComponentAdapterError.invalid }
        return count
    }

    func total() throws -> Int? {
        if rowCount == 0 { return nil }
        guard rowCount == 1, let row = rows.first,
              (row["dimensionValues"] ?? .array([])) == .array([]),
              let fields = row["metricValues"]?.arrayValue, fields.count == 1
        else { throw ComponentAdapterError.invalid }
        return try sessions(fields[0])
    }

    func items(_ dates: GA4Days, scope: GA4Scope) throws -> [CJ] {
        var keys = Set<String>()
        guard rows.count <= GA4Scope.pageSize else { throw ComponentAdapterError.invalid }
        return try rows.map { row in
            guard let values = row["dimensionValues"]?.arrayValue, values.count == 2,
                  let raw = values[0]["value"]?.stringValue, raw.wholeMatch(of: /[0-9]{8}/) != nil,
                  let medium = values[1]["value"]?.stringValue, !medium.isEmpty, medium.utf8.count <= 2048,
                  !scope.organic || medium == Self.organic, keys.insert(raw + medium).inserted,
                  let fields = row["metricValues"]?.arrayValue, fields.count == 2,
                  let value = fields[1]["value"]?.stringValue, value.utf8.count <= 40,
                  let rate = Double(value), rate.isFinite, (0...1).contains(rate)
            else { throw ComponentAdapterError.invalid }
            let day = "\(raw.prefix(4))-\(raw.dropFirst(4).prefix(2))-\(raw.suffix(2))"
            _ = try GA4Days.parse(day)
            guard (dates.start...dates.end).contains(day) else { throw ComponentAdapterError.invalid }
            return .object(["date": .string(day), "sourceMedium": .string(GA4API.label(medium)),
                            "sessions": .int(try sessions(fields[0])), "engagementRate": .number(rate)])
        }
    }
}
