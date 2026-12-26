import AidesCore
import Foundation

/// Presentation lineage only. M03 can attach a device-produced summary
/// without granting the desktop access to individual HealthKit records.
/// Deliberately independent of the active connector/operation allowlist.
struct HealthSummaryOrigin {
    enum Source: String { case polar, googlehealth, appleHealth }
    enum Producer: String { case workspaceHost, pairedPhone }
    let source: Source
    let producer: Producer
    let metricPermission: String
    let captureDevices: Set<String>

    var fields: CJ {
        .object(["source": .string(source.rawValue), "producer": .string(producer.rawValue),
                 "metricPermission": .string(metricPermission),
                 "captureDevices": .array(captureDevices.sorted().map(CJ.string))])
    }
}

/// One ephemeral accumulator per provider, connection generation and metric.
/// Never combine measurements across accounts, devices or services by name.
/// This receives only normalized adapter rows, not raw provider documents.
struct HealthStatistics {
    let query: HealthReviewQuery
    let choice: HealthReviewQuery.Choice
    private struct Sample {
        let day: String
        let start: Date
        let end: Date?
        let revision: Date?
        let value: Double?
        let detail: CJ
    }
    private var samples = [String: Sample]()
    private var incomplete = false
    private var retry: Int?
    private var failure: String?
    private var seen = 0
    private var fetched = 0

    init(query: HealthReviewQuery, choice: HealthReviewQuery.Choice) {
        self.query = query
        self.choice = choice
    }

    /// Both periods for the same account share the ID namespace. A newer
    /// revision may move a record across the period boundary.
    mutating func consume(_ data: CJ, at date: Date = .now) throws -> Bool {
        let ranges = query.window.ranges
        guard seen < ranges.count, failure == nil, retry == nil else { throw ComponentAdapterError.invalid }
        let range = ranges[seen]
        guard data["resource"] == .string(choice.resource),
              data["source"] == .string(choice.provider.attribution),
              data["from"] == .string(range.lowerBound), data["to"] == .string(range.upperBound),
              let rows = data["items"]?.arrayValue, rows.count <= 512,
              let status = data["status"]?.stringValue, ["ok","empty","partial","rateLimited","offline"].contains(status),
              status == "partial" || ((status == "ok") == !rows.isEmpty) else { throw ComponentAdapterError.invalid }
        if let delay = data["retryAfter"] {
            guard let seconds = delay.intValue, (1...86_400).contains(seconds) else { throw ComponentAdapterError.invalid }
            retry = seconds
        }
        if status == "rateLimited" || status == "offline" { failure = status; return false }
        for row in rows {
            guard let id = row["id"]?.stringValue, id.wholeMatch(of: /[A-Za-z0-9_-]{1,128}/) != nil
            else { throw ComponentAdapterError.invalid }
            let sample = try parse(row, in: range)
            if let old = samples[id] {
                if old.detail == sample.detail { continue }
                guard let current = sample.revision, let prior = old.revision, current != prior
                else { throw ComponentAdapterError.conflict }
                if prior > current { continue }
            }
            samples[id] = sample
        }
        incomplete = incomplete || status == "partial" || retry != nil
        fetched = Int(date.timeIntervalSince1970)
        seen += 1
        return seen < ranges.count && !incomplete
    }

    private func parse(_ row: CJ, in range: Range<String>) throws -> Sample {
        let invalid = ComponentAdapterError.invalid
        let polar = choice.provider == .polar
        let weight = query.metric == .weight
        let rawStart = row[weight ? "time" : "start"]?.text ?? ""
        let localClock = polar && query.metric == .activity
        let start = try PolarTime.timestamp(rawStart, offsetRequired: !localClock)
        let end = try row["end"].map { try PolarTime.timestamp($0.text, offsetRequired: !localClock) }
        let revision = try row["modified"].map { try PolarTime.timestamp($0.text, offsetRequired: !polar) }
        let local = query.metric == .sleep ? row["end"]?.text ?? "" : rawStart
        let day = row["date"]?.text ?? String(local.prefix(10))
        guard range.contains(day), PolarTime.day(day) != nil else { throw invalid }
        let device = row["device"]?.text ?? ""
        guard !polar || row["device"] == nil else { throw invalid }
        if !polar && !weight && !["Fitbit","Pixel Watch","Google wearable"].contains(device) { throw invalid }
        var keys: Set<String> = ["id","modified","device"]
        var value: Double?
        switch query.metric {
        case .sleep:
            guard let end, end > start, let span = row["spanSeconds"]?.intValue,
                  Double(span) == end.timeIntervalSince(start).rounded() else { throw invalid }
            if let asleep = row["asleepSeconds"] {
                guard let seconds = asleep.intValue, (0...span).contains(seconds) else { throw invalid }
                value = Double(seconds)
            }
            keys.formUnion(["start","end","asleepSeconds","spanSeconds"])
            if polar { keys.formUnion(["startOffsetSeconds","endOffsetSeconds"]) }
        case .activity:
            guard let millis = row["durationMillis"]?.intValue, (0...7_776_000_000).contains(millis) else { throw invalid }
            if !polar {
                guard let end, end > start, abs(Double(millis) - end.timeIntervalSince(start) * 1000) <= 0.501
                else { throw invalid }
            }
            // Polar's own recorded duration can exclude pauses. Never
            // subtract two unzoned local training timestamps.
            value = Double(millis) / 1000
            keys.formUnion(["start","end","durationMillis","sport"])
            if polar {
                keys.formUnion(["offsetMinutes","distanceMeters"])
                if query.heartRate { keys.insert("averageBpm") }
            }
        case .weight:
            guard !polar, ["manual","scale"].contains(device), query.origin == "both" || device == query.origin,
                  case let .number(measurement) = row["value"], (0...2205).contains(measurement),
                  row["unit"] == .string(query.unit) else { throw invalid }
            value = measurement
            keys.formUnion(["time","unit","value"])
        }
        var detail = (row.objectValue ?? [:]).filter { keys.contains($0.key) }
        detail["date"] = .string(day)
        return Sample(day: day, start: start, end: end, revision: revision, value: value, detail: .object(detail))
    }

    /// Run after revision resolution and before separating either calendar
    /// period. A long interval may contain several shorter disjoint ones.
    /// Endpoints are half-open: waking as another interval starts is valid.
    private func overlappingSleepDays(_ sorted: [Sample]) -> Set<String> {
        guard query.metric == .sleep else { return [] }
        var days = Set<String>()
        var furthest: (end: Date, day: String)?
        for sample in sorted {
            guard let end = sample.end else { continue }
            if let prior = furthest, prior.end > sample.start {
                days.insert(prior.day)
                days.insert(sample.day)
                if prior.end >= end { continue }
            }
            furthest = (end, sample.day)
        }
        return days
    }

    private func period(_ dates: ArraySlice<String>, byDay: [String: [Sample]], overlaps: Set<String>) -> CJ {
        var values = [Double]()
        var unknown = 0
        let rows: [CJ] = dates.map { day in
            let records = byDay[day] ?? []
            var result: [String: CJ] = ["date": .string(day), "items": .array(records.map(\.detail))]
            let measurements = records.compactMap(\.value)
            // Reconciled sleep intervals can still overlap or lack stages.
            // Neither the clock span nor a known subset is a full night's sleep.
            if !records.isEmpty {
                if overlaps.contains(day) || measurements.count != records.count {
                    result["unknown"] = .bool(true)
                    unknown += 1
                } else {
                    let sum = measurements.reduce(0, +)
                    let value = query.metric == .weight ? sum / Double(records.count) : sum
                    result["value"] = .number(value)
                    values.append(value)
                }
            }
            return .object(result)
        }
        var result: [String: CJ] = [
            "days": .array(rows), "valid": .int(values.count), "missing": .int(rows.count - values.count),
            "unknown": .int(unknown), "unit": .string(query.metric == .weight ? query.unit : "seconds")
        ]
        if !values.isEmpty {
            let total = values.reduce(0, +)
            result["mean"] = .number(total / Double(values.count))
            if query.metric != .weight { result["total"] = .number(total) }
        }
        return .object(result)
    }

    var column: CJ {
        var result: [String: CJ] = ["source": .string(choice.provider.attribution)]
        if let retry { result["retryAfter"] = .int(retry) }
        guard seen > 0 else {
            result["status"] = .string(failure ?? "unavailable")
            return .object(result)
        }
        let window = query.window
        let source: HealthSummaryOrigin.Source = choice.provider == .polar ? .polar : .googlehealth
        let devices = samples.values.compactMap { $0.detail["device"]?.stringValue }
        result["origin"] = HealthSummaryOrigin(source: source, producer: .workspaceHost,
                                               metricPermission: choice.resource, captureDevices: Set(devices)).fields
        let partial = incomplete || seen < window.ranges.count
        result["status"] = .string(partial ? "partial" : samples.isEmpty ? "empty" : "ok")
        result["fetched"] = .int(fetched)
        let sorted = samples.values.sorted {
            if $0.start == $1.start { return ($0.detail["id"]?.text ?? "") < ($1.detail["id"]?.text ?? "") }
            return $0.start < $1.start
        }
        let overlaps = overlappingSleepDays(sorted)
        let byDay = Dictionary(grouping: sorted, by: \.day)
        let current = period(window.dates[window.days..<(2 * window.days)], byDay: byDay, overlaps: overlaps)
        result["current"] = current
        if window.compare {
            let previous = period(window.dates[..<window.days], byDay: byDay, overlaps: overlaps)
            result["previous"] = previous
            if !partial, case let .number(before) = previous["mean"], case let .number(now) = current["mean"] {
                result["delta"] = .number(now - before)
            }
        }
        return .object(result)
    }
}
