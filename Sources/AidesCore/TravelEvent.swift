import CryptoKit
import Foundation

/// A human chooses one confirmed departure in a visible itinerary. The
/// command deliberately omits the title, booking number and document IDs.
/// This lookup key is never authority to read or modify either dataset.
package struct TravelEvent: Equatable, Sendable {
    package let reference: String
    package let date: String
    package let time: String
    package let zone: String
    package let eventID: String

    package init?(item: ComponentJSON, connector: UUID) {
        guard let id = item["id"]?.stringValue.flatMap(UUID.init(uuidString:)),
              let version = item["version"]?.intValue, version >= 0,
              item["status"] == .string("confirmed"),
              ["booking","leg"].contains(item["kind"]?.stringValue ?? ""),
              let start = item["start"]?.stringValue,
              start.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:00[+-][0-9]{2}:[0-9]{2}/) != nil,
              let instant = try? Date(start, strategy: .iso8601),
              let name = item["zone"]?.stringValue, let location = TimeZone(identifier: name),
              TimeZone.knownTimeZoneIdentifiers.contains(name) || name == "UTC" else { return nil }
        var clock = Calendar(identifier: .gregorian)
        clock.timeZone = location
        let local = clock.dateComponents([.year,.month,.day,.hour,.minute,.second], from: instant)
        guard let y = local.year, let m = local.month, let d = local.day,
              let h = local.hour, let minute = local.minute else { return nil }
        let day = String(format: "%04d-%02d-%02d", y,m,d)
        let hour = String(format: "%02d:%02d", h,minute)
        // The local Calendar schema cannot represent a repeated wall time.
        let prior = instant.addingTimeInterval(-86400)
        guard start.hasPrefix(day + "T" + hour),
              clock.nextDate(after: prior, matching: local, matchingPolicy: .strict, repeatedTimePolicy: .first) == instant,
              clock.nextDate(after: prior, matching: local, matchingPolicy: .strict, repeatedTimePolicy: .last) == instant else { return nil }
        date = day
        time = hour
        zone = name
        func digest(_ text: String) -> String {
            SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        // Stable across re-binding and version changes, so rescheduling a
        // booking cannot silently create a second event in the same calendar.
        eventID = "travel-" + digest(id.uuidString)
        reference = String(digest([connector.uuidString, id.uuidString, String(version), start, name].joined(separator: "|")).prefix(20))
    }

    package var description: String { [reference, date, time, zone].joined(separator: " ") }
    package func command(area: String, chinese: Bool) -> String {
        chinese ? "将行程 \(description) 添加到「\(area)」日历" : "Add travel event \(description) to \(area) calendar"
    }

    package var record: ComponentJSON {
        .object(["title":.string("Travel"),"id":.string(eventID),"date":.string(date),
                 "time":.string(time),"timeZone":.string(zone)])
    }
}
