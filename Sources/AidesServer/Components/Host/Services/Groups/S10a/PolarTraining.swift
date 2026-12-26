import AidesCore
import Foundation

enum PolarTraining {
    /// A training session is the aggregate. Never add exercises or transfer
    /// their routes, notes, location or physiological profile.
    static func sessions(_ rows: [CJ], selection: PolarSelection) throws -> [CJ] {
        guard rows.count <= 2048 else { throw ComponentAdapterError.limit }
        var byID = [String:(revision: Date, value: CJ)]()
        for row in rows {
            guard let id = row["identifier"]?["id"]?.stringValue, validID(id),
                  let modified = row["modified"]?.stringValue,
                  let start = row["startTime"]?.stringValue,
                  let duration = integer(row["durationMillis"]), (0...3_888_000_000).contains(duration)
            else { throw ComponentAdapterError.invalid }
            _ = try PolarTime.timestamp(start, offsetRequired: false)
            let date = String(start.prefix(10))
            guard selection.from <= date, date < selection.to else { throw ComponentAdapterError.invalid }
            // UTC on AccessLink, including when its text omits the trailing Z.
            let revision = try PolarTime.timestamp(modified, offsetRequired: false)
            var item: [String:CJ] = [
                "id": .string(id), "date": .string(date), "start": .string(start),
                "modified": .string(modified), "durationMillis": .int(duration)
            ]
            if let end = row["stopTime"]?.stringValue {
                _ = try PolarTime.timestamp(end, offsetRequired: false)
                item["end"] = .string(end)
            }
            if let sport = row["sport"]?["id"]?.stringValue, validID(sport) { item["sport"] = .string(sport) }
            if case let .number(meters) = row["distanceMeters"], meters.isFinite, meters >= 0 {
                item["distanceMeters"] = .number(meters)
            }
            if let offset = row["timezoneOffsetMinutes"]?.intValue, (-840...840).contains(offset) {
                item["offsetMinutes"] = .int(offset)
            }
            if selection.heartRate, let rate = integer(row["hrAvg"]), (1...999).contains(rate) {
                item["averageBpm"] = .int(rate)
            }
            if let old = byID[id] {
                if old.revision > revision { continue }
                if old.revision == revision && old.value != .object(item) { throw ComponentAdapterError.conflict }
            }
            byID[id] = (revision, .object(item))
        }
        guard byID.count <= 256 else { throw ComponentAdapterError.limit }
        return byID.values.map(\.value).sorted {
            ($0["start"]?.text ?? "", $0["id"]?.text ?? "") < ($1["start"]?.text ?? "", $1["id"]?.text ?? "")
        }
    }

    private static func validID(_ id: String) -> Bool {
        id.wholeMatch(of: /[A-Za-z0-9_-]{1,128}/) != nil
    }

    private static func integer(_ value: CJ?) -> Int? {
        if let number = value?.intValue { return number }
        guard let string = value?.stringValue, string.wholeMatch(of: /[0-9]{1,12}/) != nil else { return nil }
        return Int(string)
    }
}
