import AidesCore
import Foundation

/// A single paid result set. Local airport and time choices stay on the host.
/// Do not follow cursors, widen a window or guess the first matching flight.
struct AeroFlightQuery: Sendable {
    static let keys: Set<String> = ["flight", "airport", "day", "zone", "time", "acceptCharge"]
    static let byteLimit = 262_144
    let flight, airport, time: String
    let zone: TimeZone
    let day: DateInterval

    init(_ input: CJ) throws {
        guard input["acceptCharge"] == .bool(true) else { throw ComponentAdapterError.denied }
        guard let fields = input.objectValue, Set(fields.keys) == Self.keys,
              let number = input["flight"]?.stringValue, number.utf8.allSatisfy({ $0 < 128 }),
              let from = input["airport"]?.stringValue, from.utf8.allSatisfy({ $0 < 128 }),
              let name = input["zone"]?.stringValue, name.utf8.count <= 80,
              name == "UTC" || (name.contains("/") && TimeZone.knownTimeZoneIdentifiers.contains(name)),
              let zone = TimeZone(identifier: name),
              let date = input["day"]?.stringValue,
              date.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil,
              let time = input["time"]?.stringValue,
              time.isEmpty || time.wholeMatch(of: /(?:[01][0-9]|2[0-3]):[0-5][0-9]/) != nil
        else { throw ComponentAdapterError.invalid }
        flight = number.uppercased()
        airport = from.uppercased()
        guard flight.wholeMatch(of: /(?:[A-Z]{2,3}|[A-Z][0-9]|[0-9][A-Z])[0-9]{1,4}/) != nil,
              airport.wholeMatch(of: /[A-Z]{3}/) != nil else { throw ComponentAdapterError.invalid }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let stamp = date + " " + (time.isEmpty ? "12:00" : time)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = zone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        guard let instant = formatter.date(from: stamp), formatter.string(from: instant) == stamp,
              let interval = calendar.dateInterval(of: .day, for: instant)
        else { throw ComponentAdapterError.invalid }
        self.zone = zone
        self.time = time
        day = interval
    }

    func lookup(now: Date, get: ([String], [URLQueryItem]) async throws -> ServiceResponse) async throws -> CJ {
        let start = max(day.start, now.addingTimeInterval(-48 * 3600))
        let end = min(day.end.addingTimeInterval(-1), now.addingTimeInterval(48 * 3600 - 1))
        guard end > start else { return result("outOfRange", now) }
        // A partially covered day may exclude the explicitly selected time.
        // Both instances of a repeated hour remain eligible for disambiguation.
        if !time.isEmpty {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            let components = DateComponents(hour: Int(time.prefix(2)), minute: Int(time.suffix(2)))
            let policies: [Calendar.RepeatedTimePolicy] = [.first, .last]
            guard policies.contains(where: { policy in
                guard let occurrence = calendar.nextDate(after: day.start.addingTimeInterval(-1),
                    matching: components, matchingPolicy: .strict, repeatedTimePolicy: policy)
                else { return false }
                return occurrence < day.end && occurrence.addingTimeInterval(60) > start && occurrence <= end
            }) else { return result("outOfRange", now) }
        }
        let query: [URLQueryItem] = [
            .init(name: "ident_type", value: "designator"), .init(name: "max_pages", value: "1"),
            .init(name: "start", value: start.ISO8601Format()), .init(name: "end", value: end.ISO8601Format())
        ]
        try Task.checkCancellation()
        let response: ServiceResponse
        do { response = try await get(["flights", flight], query) }
        catch ServiceTransportError.timeout { return result("unavailable", now) }
        catch ServiceTransportError.connection { return result("unavailable", now) }
        try Task.checkCancellation()
        switch response.status {
        case 200: break
        case 401...403: return result("restricted", now)
        case 429: return result("rateLimited", now, retry: response.retryAfter)
        case 408, 500...599: return result("unavailable", now, retry: response.retryAfter)
        default: throw ComponentAdapterError.failed
        }
        guard response.body.count <= Self.byteLimit else { throw ComponentAdapterError.limit }
        guard let body = try? ComponentJSONDocument.decode(response.body, path: "flight", maxDepth: 12),
              let flights = body["flights"]?.arrayValue, flights.count <= 15,
              body["num_pages"] == nil || [0, 1].contains(body["num_pages"]?.intValue ?? -1)
        else { throw ComponentAdapterError.invalid }
        if let links = body["links"], links != .null {
            guard links.objectValue != nil else { throw ComponentAdapterError.invalid }
            if let next = links["next"], next != .null { return result("partial", now) }
        }
        var matches = [String: CJ]()
        let wall = DateFormatter()
        wall.locale = Locale(identifier: "en_US_POSIX")
        wall.timeZone = zone
        wall.dateFormat = "HH:mm"
        for row in flights {
            guard let id = row["fa_flight_id"]?.stringValue, (1...256).contains(id.utf8.count),
                  let ident = row["ident"]?.stringValue, !ident.isEmpty else { throw ComponentAdapterError.invalid }
            guard [ident, row["ident_iata"]?.stringValue, row["ident_icao"]?.stringValue].contains(flight)
            else { continue }
            guard let origin = row["origin"]?["code_iata"]?.stringValue else { return result("partial", now) }
            guard origin == airport else { continue }
            guard let local = row["origin"]?["timezone"]?.stringValue,
                  let reported = TimeZone(identifier: local),
                  reported.identifier == zone.identifier else { return result("checkZone", now) }
            guard let departure = try Self.instant(row["scheduled_out"]) else { return result("partial", now) }
            guard departure >= start, departure <= end, time.isEmpty || wall.string(from: departure) == time
            else { continue }
            let projection = try project(row, departure: departure)
            if let previous = matches[id], previous != projection { return result("ambiguous", now) }
            matches[id] = projection
        }
        if matches.count > 1 { return result("ambiguous", now) }
        let truncated = start > day.start || end < day.end.addingTimeInterval(-1)
        guard let match = matches.values.first else { return result(truncated ? "partial" : "empty", now) }
        let incomplete = match["flightStatus"] == nil || match["destination"] == nil
        return result(incomplete || truncated ? "partial" : "ok", now, item: match)
    }

    private static func instant(_ value: CJ?) throws -> Date? {
        guard let value, value != .null else { return nil }
        guard let text = value.stringValue,
              text.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z/) != nil,
              let parsed = try? Date(text, strategy: .iso8601), parsed.ISO8601Format() == text
        else { throw ComponentAdapterError.invalid }
        return parsed
    }

    private func project(_ row: CJ, departure: Date) throws -> CJ {
        var fields: [String: CJ] = ["flight": .string(flight), "airport": .string(airport),
                                   "scheduledOut": .string(departure.ISO8601Format())]
        if let to = row["destination"]?["code_iata"]?.stringValue, to.wholeMatch(of: /[A-Z]{3}/) != nil {
            fields["destination"] = .string(to)
        }
        if let text = row["status"]?.stringValue, (1...128).contains(text.utf8.count),
           text.utf8.allSatisfy({ (32...126).contains($0) }) {
            fields["flightStatus"] = .string(text)
        }
        for key in ["cancelled", "diverted"] {
            if let value = row[key], value != .null {
                guard value.boolValue != nil else { throw ComponentAdapterError.invalid }
                fields[key] = value
            }
        }
        for (source, target) in [("estimated_out","estimatedOut"), ("actual_out","actualOut"),
                                 ("scheduled_in","scheduledIn"), ("estimated_in","estimatedIn"), ("actual_in","actualIn")] {
            if let date = try Self.instant(row[source]) { fields[target] = .string(date.ISO8601Format()) }
        }
        return .object(fields)
    }

    private func result(_ outcome: String, _ now: Date, item: CJ? = nil, retry: Int? = nil) -> CJ {
        let stamp = now.ISO8601Format()
        var summary: [String: CJ] = [
            "outcome": .string(outcome), "checkedAt": .string(stamp),
            "source": .string("Contains AeroAPI data © FlightAware LLC " + stamp.prefix(4))
        ]
        if let retry, (0...9_007_199_254_740_991).contains(retry) { summary["retryAfter"] = .int(retry) }
        return .object(["summary": .array([.object(summary)]), "items": .array(item.map { [$0] } ?? [])])
    }
}
