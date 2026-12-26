import Foundation
import AidesCore

/// Extra invariants for schema v1. The storage gateway still owns the immutable
/// approved input, resource grant, row versions and transactional write.
enum EcoN15 {
    static func validate(_ input: CJ, execution: CJ, dataset: ComponentDataset,
                         binding: UUID, in state: ServerState) throws {
        guard dataset.definition["id"] == .string("itinerary"),
              dataset.definition["version"] == .int(1),
              execution["slot"] == .string("itinerary"),
              input["revision"] == .int(dataset.revision) else { throw ComponentAdapterError.conflict }
        let items = dataset.records["items"] ?? []
        let trips = dataset.records["trips"] ?? []
        func activeTrip(_ item: CJ) throws {
            guard let trip = item["trip"], trips.contains(where: {
                $0["id"] == trip && $0["archived"] == .bool(false)
            }) else { throw ComponentAdapterError.conflict }
        }
        if execution["action"] == .string("delete") {
            guard execution["collection"] == .string("items"),
                  let old = items.first(where: { $0["id"] == input["id"] }) else { throw ComponentAdapterError.conflict }
            try activeTrip(old)
            return
        }
        let invalid = ComponentAdapterError.invalid
        guard execution["action"] == .string("commit"),
              let records = input["records"]?.arrayValue, records.count == 1, let row = records.first,
              row["id"]?.uuid != nil, try !text(row, "title").isEmpty else { throw invalid }
        if execution["collection"] == .string("trips") {
            guard row["archived"]?.boolValue != nil else { throw invalid }
            return
        }
        guard execution["collection"] == .string("items") else { throw invalid }
        try activeTrip(row)
        if let old = items.first(where: { $0["id"] == row["id"] }) {
            guard old["trip"] == row["trip"], old["kind"] == row["kind"] else { throw ComponentAdapterError.conflict }
        }
        try validateItem(row)
        if row["kind"] == .string("file") {
            guard let id = row["file"]?["id"]?.uuid, let version = row["file"]?["version"]?.intValue,
                  let active = try? state.activeBinding(binding), active.area == dataset.area,
                  let docs = try? state.grantedDocuments(active, slot: "documents", permission: "list"),
                  docs.contains(where: { $0.id == id && $0.version == version })
            else { throw ComponentAdapterError.denied }
        }
    }

    private static func text(_ row: CJ, _ key: String) throws -> String {
        guard let value = row[key]?.stringValue,
              value.rangeOfCharacter(from: .controlCharacters) == nil,
              value == value.trimmingCharacters(in: .whitespacesAndNewlines)
        else { throw ComponentAdapterError.invalid }
        return value
    }

    static func validateItem(_ row: CJ) throws {
        let invalid = ComponentAdapterError.invalid
        let kind = try text(row,"kind"), status = try text(row,"status")
        let start = try text(row,"start"), end = try text(row,"end")
        let zone = try text(row,"zone"), endZone = try text(row,"endZone")
        let from = try text(row,"from"), to = try text(row,"to")
        let source = try text(row,"source"), code = try text(row,"code")
        guard !source.isEmpty, status != "packed" || kind == "packing",
              kind == "file" || row["file"] == .object([:]) else { throw invalid }
        let untimed = start.isEmpty && end.isEmpty && zone.isEmpty && endZone.isEmpty
        switch kind {
        case "leg", "booking":
            if kind == "booking" && untimed { return }
            guard kind != "leg" || (!from.isEmpty && !to.isEmpty),
                  try instant(start, zone: zone) < instant(end, zone: endZone) else { throw invalid }
        case "stay":
            guard zone.isEmpty, endZone.isEmpty, start < end else { throw invalid }
            try day(start)
            try day(end)
        case "packing", "file":
            guard untimed, from.isEmpty, to.isEmpty, code.isEmpty else { throw invalid }
        default: throw invalid
        }
    }

    private static func day(_ source: String) throws {
        try ComponentSchema.check(.string(source), .object(["type":.string("string"), "format":.string("date")]))
    }

    /// Require the observed offset. Round-tripping the wall time through the
    /// supplied IANA zone rejects gaps and accepts either side of a repeated hour.
    static func instant(_ stamp: String, zone: String) throws -> Date {
        guard stamp.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}T([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9][+-]([01][0-9]|2[0-3]):[0-5][0-9]/) != nil,
              zone == "UTC" || (zone.contains("/") && TimeZone.knownTimeZoneIdentifiers.contains(zone)),
              let region = TimeZone(identifier: zone), !stamp.hasSuffix("-00:00"),
              let date = try? Date(stamp, strategy: .iso8601),
              let hours = Int(stamp.suffix(5).prefix(2)), let minutes = Int(stamp.suffix(2)),
              region.secondsFromGMT(for: date) == (stamp.suffix(6).first == "-" ? -1 : 1) * (hours * 3600 + minutes * 60)
        else { throw ComponentAdapterError.invalid }
        try day(String(stamp.prefix(10)))
        return date
    }
}
