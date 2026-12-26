import AidesCore
import Foundation

/// Standard JSON projection documented by MBTA. Unknown messages never
/// replace scheduled times. Only a fresh FULL_DATASET is eligible for display.
struct TransitFeed {
    let state: String
    var time: Int?
    var entities: [CJ] = []

    static func parse(_ bytes: Data, kind: String, now: Int, version: String) -> Self {
        guard bytes.count <= 4 << 20,
              let feed = try? ComponentJSONDocument.decode(bytes, path: "GTFS", maxDepth: 16),
              let header = feed["header"], let timestamp = header["timestamp"]?.intValue,
              timestamp > 0, timestamp <= now + 30,
              [.string("1.0"), .string("2.0")].contains(header["gtfs_realtime_version"]),
              header["incrementality"] == nil || header["incrementality"] == .string("FULL_DATASET"),
              header["feed_version"] == nil || header["feed_version"] == .string(version),
              let entities = feed["entity"]?.arrayValue, entities.count <= 10_000
        else { return Self(state: "invalid") }
        guard now - timestamp <= (kind == "trip_update" ? 90 : 600) else {
            return Self(state: "stale", time: timestamp)
        }
        var seen = Set<String>()
        var records = [CJ]()
        for item in entities {
            guard let id = item["id"]?.stringValue, !id.isEmpty, seen.insert(id).inserted,
                  item["is_deleted"] == nil || item["is_deleted"] == .bool(false),
                  let value = item[kind], value.objectValue != nil else { return Self(state: "invalid") }
            records.append(value)
        }
        return Self(state: "fresh", time: timestamp, entities: records)
    }

    private func matches(_ id: CJ, _ board: TransitSchedule, _ trip: TransitSchedule.Trip) -> Bool {
        guard id.objectValue != nil else { return false }
        return (id["trip_id"] == nil || id["trip_id"] == .string(trip.id)) &&
            (id["route_id"] == nil || id["route_id"] == .string(board.route)) &&
            (id["direction_id"] == nil || id["direction_id"]?.intValue == trip.direction) &&
            (id["start_date"] == nil || id["start_date"] == .string(board.day)) &&
            (id["start_time"] == nil || id["start_time"] == .string(trip.start))
    }

    func prediction(_ board: TransitSchedule, trip: TransitSchedule.Trip,
                    scheduled: Int, now: Int) -> (String, Int?) {
        let plan: (String, Int?) = ("scheduled", nil)
        guard scheduled >= now - 3600, scheduled <= now + 86400 else { return plan }
        let updates = entities.filter { update in
            guard let id = update["trip"], id["trip_id"] == .string(trip.id),
                  id["start_date"] == .string(board.day), matches(id, board, trip) else { return false }
            return true
        }
        guard updates.count == 1, let update = updates.first else { return plan }
        if let timestamp = update["timestamp"] {
            guard let value = timestamp.intValue, value >= now - 90, value <= now + 30 else { return plan }
        }
        let relationship = update["trip"]?["schedule_relationship"]
        if relationship == .string("CANCELED") || relationship == .string("DELETED") { return ("cancelled", nil) }
        guard relationship == nil || relationship == .string("SCHEDULED"),
              let changes = update["stop_time_update"]?.arrayValue else { return plan }
        let matching = changes.filter { change in
            if let sequence = change["stop_sequence"] {
                return sequence.intValue == trip.sequence &&
                    (change["stop_id"] == nil || change["stop_id"] == .string(board.stop))
            }
            return !trip.repeats && change["stop_id"] == .string(board.stop)
        }
        guard matching.count == 1, let change = matching.first else { return plan }
        if change["schedule_relationship"] == .string("SKIPPED") { return ("skipped", nil) }
        guard change["schedule_relationship"] == nil || change["schedule_relationship"] == .string("SCHEDULED"),
              change["stop_time_properties"]?["assigned_stop_id"] == nil,
              let event = change["departure"] else { return plan }
        if board.type == 3, let uncertainty = event["uncertainty"] {
            guard let seconds = uncertainty.intValue, (0...301).contains(seconds), seconds != 300 else { return plan }
        }
        let delay: Int
        if let value = event["time"] {
            guard let estimate = value.intValue, estimate > 0 else { return plan }
            delay = estimate - scheduled
        } else if let value = event["delay"]?.intValue { delay = value }
        else { return plan }
        guard (-3600...86400).contains(delay) else { return plan }
        return (delay == 0 ? "onTime" : delay > 0 ? "delayed" : "early", delay)
    }

    func warnings(_ board: TransitSchedule, trip: TransitSchedule.Trip, at instant: Int) -> [String] {
        entities.compactMap { alert in
            if let active = alert["active_period"] {
                guard let periods = active.arrayValue, periods.isEmpty || periods.contains(where: { period in
                    guard period.objectValue != nil, period["start"] != nil || period["end"] != nil else { return false }
                    return (period["start"] == nil || (period["start"]?.intValue ?? Int.max) <= instant) &&
                        (period["end"] == nil || instant < (period["end"]?.intValue ?? 0))
                }) else { return nil }
            }
            guard let targets = alert["informed_entity"]?.arrayValue, targets.contains(where: { target in
                guard let fields = target.objectValue, !fields.isEmpty,
                      Set(fields.keys).isSubset(of: ["agency_id","route_id","route_type","direction_id","trip","stop_id"]),
                      target["agency_id"] == nil || target["agency_id"] == .string(board.agency),
                      target["route_id"] == nil || target["route_id"] == .string(board.route),
                      target["route_type"] == nil || target["route_type"]?.intValue == board.type,
                      target["direction_id"] == nil || target["direction_id"]?.intValue == trip.direction,
                      target["stop_id"] == nil || target["stop_id"] == .string(board.stop) ||
                        (board.station != nil && target["stop_id"]?.stringValue == board.station) else { return false }
                if let descriptor = target["trip"] {
                    return descriptor["trip_id"] == .string(trip.id) && matches(descriptor, board, trip)
                }
                return true
            }), let translations = alert["header_text"]?["translation"]?.arrayValue,
              let title = (translations.first { $0["language"] == .string("en") } ?? translations.first)?["text"]?.stringValue,
              !title.isEmpty, title.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            return title.utf8.count <= 240 ? title : String(decoding: title.utf8.prefix(232), as: UTF8.self) + "…"
        }
    }
}
