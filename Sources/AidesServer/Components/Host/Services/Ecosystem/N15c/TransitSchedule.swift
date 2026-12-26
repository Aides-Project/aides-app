import AidesCore
import Foundation

/// A reviewed, calendar-expanded slice of MBTA_GTFS for one route, service day
/// and boarding stop. Only non-frequency trips with a deterministic timetable.
/// The component cannot provide its own schedule, source or license.
struct TransitSchedule: Decodable, Sendable {
    struct Trip: Decodable, Sendable {
        let id: String
        let direction: Int
        let destination: String
        let start: String
        let sequence: Int
        let seconds: Int
        let repeats: Bool
    }

    let version: String
    let agency: String
    let route: String
    let type: Int
    let day: String
    let stop: String
    let station: String?
    let name: String
    let trips: [Trip]

    static func valid(_ id: String) -> Bool {
        id.wholeMatch(of: /[A-Za-z0-9_.-]{1,80}/) != nil
    }

    static func epoch(_ day: String) throws -> Int {
        guard day.wholeMatch(of: /20[0-9]{6}/) != nil,
              let zone = TimeZone(identifier: "America/New_York") else { throw ComponentAdapterError.invalid }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let date = DateComponents(year: Int(day.prefix(4)), month: Int(day.dropFirst(4).prefix(2)),
                                  day: Int(day.suffix(2)), hour: 12)
        guard date.isValidDate(in: calendar), let noon = calendar.date(from: date) else {
            throw ComponentAdapterError.invalid
        }
        // GTFS service-day seconds start at local noon minus twelve elapsed hours.
        return Int(noon.timeIntervalSince1970) - 43_200
    }

    static func stamp(_ seconds: Int) -> String {
        let format = ISO8601DateFormatter()
        format.timeZone = TimeZone(identifier: "America/New_York")
        return format.string(from: Date(timeIntervalSince1970: Double(seconds)))
    }

    func selected(from: String) throws -> [Trip] {
        guard from.wholeMatch(of: /([0-3][0-9]|4[0-7]):[0-5][0-9]/) != nil,
              let hours = Int(from.prefix(2)), let minutes = Int(from.suffix(2)),
              !version.isEmpty, version.utf8.count <= 120, !name.isEmpty, name.utf8.count <= 160,
              Self.valid(agency), Self.valid(route), Self.valid(stop), trips.count <= 4096,
              trips.allSatisfy({ Self.valid($0.id) && (0...1).contains($0.direction) &&
                (0..<172800).contains($0.seconds) && $0.sequence >= 0 &&
                !$0.destination.isEmpty && $0.destination.utf8.count <= 160 }),
              Set(trips.map { "\($0.id):\($0.sequence)" }).count == trips.count
        else { throw ComponentAdapterError.invalid }
        let minimum = hours * 3600 + minutes * 60
        return trips.filter { $0.seconds >= minimum }.sorted {
            ($0.seconds, $0.id, $0.sequence) < ($1.seconds, $1.id, $1.sequence)
        }
    }
}
