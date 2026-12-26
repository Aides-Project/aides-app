import AidesCore
import Foundation

/// Intervals in Graph are half-open. A civil date is never parsed as a
/// machine-local midnight. Require a numeric offset on timed user input.
struct OutlookInterval: Sendable {
    let start: Date
    let end: Date
    let civil: Bool
    var first: String { civil ? String(start.ISO8601Format().prefix(10)) : start.ISO8601Format() }
    var last: String { civil ? String(end.ISO8601Format().prefix(10)) : end.ISO8601Format() }
    var query: [URLQueryItem] {
        [.init(name:"startDateTime",value:start.ISO8601Format()),.init(name:"endDateTime",value:end.ISO8601Format())]
    }

    init(_ first: String, _ last: String, maximum: Int? = 31) throws {
        let civil = first.count == 10
        func parse(_ raw: String) throws -> Date {
            guard (raw.count == 10) == civil else { throw ComponentAdapterError.invalid }
            let value = civil ? raw + "T00:00:00Z" : raw
            guard value.wholeMatch(of:/[0-9]{4}-(?:0[1-9]|1[0-2])-(?:0[1-9]|[12][0-9]|3[01])T(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](?:Z|[+-](?:(?:0[0-9]|1[0-3]):[0-5][0-9]|14:00))/) != nil,
                  let date = ISO8601DateFormatter().date(from:value),
                  let midnight = ISO8601DateFormatter().date(from:String(value.prefix(10)) + "T00:00:00Z"),
                  midnight.ISO8601Format().prefix(10) == value.prefix(10)
            else { throw ComponentAdapterError.invalid }
            return date
        }
        start = try parse(first)
        end = try parse(last)
        self.civil = civil
        guard end > start, maximum.map({ end.timeIntervalSince(start) <= Double($0 * 86400) }) != false
        else { throw ComponentAdapterError.invalid }
    }

    init(_ input: CJ, allowWeek: Bool) throws {
        let from = input["start"]?.stringValue, to = input["end"]?.stringValue
        if allowWeek, from == "", to == "" {
            let now = Date.now
            try self.init(String(now.ISO8601Format().prefix(10)), String(now.addingTimeInterval(604800).ISO8601Format().prefix(10)))
        } else {
            try self.init(from ?? "",to ?? "")
        }
    }

    static func graph(_ item: CJ) throws -> Self {
        guard let civil = item["isAllDay"]?.boolValue else { throw ComponentAdapterError.invalid }
        func stamp(_ key: String) throws -> String {
            guard let value = item[key], value["timeZone"] == .string("UTC"),
                  let time = value["dateTime"]?.stringValue,
                  time.wholeMatch(of:/[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.0{1,7})?Z?/) != nil,
                  !civil || time.dropFirst(10).hasPrefix("T00:00:00") else { throw ComponentAdapterError.invalid }
            return civil ? String(time.prefix(10)) : String(time.prefix(19)) + "Z"
        }
        return try Self(stamp("start"),stamp("end"),maximum:nil)
    }

    var dates: [String:CJ] {
        func instant(_ date: Date) -> CJ {
            .object(["dateTime":.string(String(date.ISO8601Format().dropLast())),"timeZone":.string("UTC")])
        }
        return ["start":instant(start),"end":instant(end)]
    }
}

struct OutlookEvent: Sendable {
    let id: String
    let interval: OutlookInterval
    let row: CJ
    let cancelled: Bool
    static func key(_ raw: String) throws -> String {
        guard raw.wholeMatch(of:/[A-Za-z0-9_+=-]{1,512}/) != nil else { throw ComponentAdapterError.invalid }
        return raw
    }

    init(_ item: CJ, resource: String, writable: Bool, binding: String) throws {
        let id = try Self.key(item.field("id"))
        let interval = try OutlookInterval.graph(item)
        let kind = try item.field("type")
        let master: String
        switch kind {
        case "singleInstance": master = ""
        case "seriesMaster": master = id
        case "occurrence","exception":
            master = try Self.key(item.field("seriesMasterId"))
            guard master != id else { throw ComponentAdapterError.invalid }
        default: throw ComponentAdapterError.invalid
        }
        guard let title = item["subject"]?.stringValue, title.utf8.count <= 2048,
              let people = item["attendees"]?.arrayValue, people.count <= 500,
              let host = item["isOrganizer"]?.boolValue, let cancelled = item["isCancelled"]?.boolValue,
              let response = item["responseStatus"]?["response"]?.stringValue,
              ["none","notResponded","organizer","accepted","tentativelyAccepted","declined"].contains(response),
              let availability = item["showAs"]?.stringValue,
              ["free","tentative","busy","oof","workingElsewhere","unknown"].contains(availability),
              let version = item["changeKey"]?.stringValue, !version.isEmpty, version.utf8.count <= 512,
              let zone = item["originalStartTimeZone"]?.stringValue, zone.utf8.count <= 128
        else { throw ComponentAdapterError.invalid }
        self.id = id
        self.interval = interval
        self.cancelled = cancelled
        let organizer = writable && host && !cancelled
        let invited = writable && !host && !cancelled && !["none","organizer"].contains(response)
        let stamp = try TaskBasis.fingerprint([binding,resource,id,version,kind,master])
        row = .object([
            "id":.string(id),"version":.string(stamp),"title":.string(title),
            "start":.string(interval.first),"end":.string(interval.last),"timeZone":.string(zone),
            "source":.string("Outlook Calendar"),"resource":.string(resource),"allDay":.bool(interval.civil),
            "series":.string(master),"kind":.string(kind),"scope":.string(kind == "seriesMaster" ? "series":"single"),
            "role":.string(organizer ? "organizer":invited ? "attendee":"reader"),"guests":.int(people.count),
            "availability":.string(availability),"response":.string(response),
            "organizer":.bool(organizer),"invited":.bool(invited)
        ])
    }

    func overlaps(_ window: OutlookInterval) -> Bool {
        !cancelled && interval.end > window.start && interval.start < window.end
    }
}
