import AidesCore
import Foundation

/// A signed source selects the existing event. The component may propose a
/// change, but only the exact value independently derived here can be approved.
struct CalendarHandoff: Sendable {
    let original: CJ
    let schedule: CJ
    let commit: CJ

    init(event: CJ, revision: Int, minutes: Int) throws {
        guard var row = event.objectValue, Set(row.keys) == ["id","version","title","date","time","timeZone"],
              let id = event["id"]?.stringValue, !id.isEmpty,
              let version = event["version"]?.intValue, version >= 0, version < Int.max,
              let title = event["title"]?.stringValue, !title.isEmpty,
              let day = event["date"]?.stringValue, let time = event["time"]?.stringValue,
              let region = event["timeZone"]?.stringValue, let zone = TimeZone(identifier: region),
              revision >= 0, revision < Int.max, minutes != 0, (-720...720).contains(minutes),
              let timestamp = NoticePlan.date(day: day, time: time, zone: region)
        else { throw ComponentAdapterError.invalid }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let before = Date(timeIntervalSince1970: Double(timestamp))
        let after = before.addingTimeInterval(TimeInterval(minutes * 60))
        // A clock transition makes elapsed time and the requested wall-clock
        // change disagree. Require an explicit new request instead of guessing.
        guard zone.secondsFromGMT(for: before) == zone.secondsFromGMT(for: after) else {
            throw ComponentAdapterError.conflict
        }
        func civil(_ date: Date) throws -> (String, String) {
            let parts = calendar.dateComponents([.year,.month,.day,.hour,.minute,.second], from: date)
            guard let y = parts.year, (1...9999).contains(y), let m = parts.month, let d = parts.day,
                  let h = parts.hour, let minute = parts.minute else { throw ComponentAdapterError.invalid }
            let start = date.addingTimeInterval(-86400)
            guard calendar.nextDate(after: start, matching: parts, matchingPolicy: .strict, repeatedTimePolicy: .first) == date,
                  calendar.nextDate(after: start, matching: parts, matchingPolicy: .strict, repeatedTimePolicy: .last) == date
            else { throw ComponentAdapterError.conflict }
            return (String(format: "%04d-%02d-%02d", y, m, d), String(format: "%02d:%02d", h, minute))
        }
        guard try civil(before) == (day, time) else { throw ComponentAdapterError.invalid }
        let (date, clock) = try civil(after)
        row["date"] = .string(date)
        row["time"] = .string(clock)
        original = event
        schedule = .object(row)
        commit = .object(["revision": .int(revision), "records": .array([.object(row)])])
    }

    var lookup: CJ {
        .object(["ids": .array([original["id"] ?? .null]), "fields": .array([.string("id"), .string("version")]), "limit": .int(1)])
    }

    func check(operation: String, input: CJ) throws {
        // Swift string equality alone accepts normalization changes. Require
        // the component to preserve the actual bytes of identifiers and title.
        let expected: CJ
        switch operation {
        case "schedule": expected = schedule
        case "commit": expected = commit
        case "list": expected = lookup
        default: throw ComponentAdapterError.denied
        }
        guard input == expected, try JSONEncoder.sortedComponent(input) == JSONEncoder.sortedComponent(expected)
        else { throw ComponentAdapterError.denied }
    }

    var preview: String {
        let start = [original["date"], original["time"]].compactMap { $0?.stringValue }.joined(separator: " ")
        let end = [schedule["date"], schedule["time"], schedule["timeZone"]].compactMap { $0?.stringValue }.joined(separator: " ")
        return start + " → " + end
    }
}
