import AidesCore
import Foundation

/// Civil dates remain dates. UTC is only used to compare them, or to expand
/// day boundaries in a time-bounded query. No implicit desktop time zone.
struct GoogleInterval: Sendable {
    let start, end: String
    let from, until: Date
    var day: Bool { start.count == 10 }
    var minimum: String { day ? start + "T00:00:00Z" : start }
    var maximum: String { day ? end + "T00:00:00Z" : end }

    static func instant(_ text: String) throws -> Date {
        let civil = String(text.prefix(10))
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate]
        guard let date = formatter.date(from:civil), formatter.string(from:date) == civil
        else { throw ComponentAdapterError.invalid }
        if text.count == 10 { return date }
        guard text.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}T(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](?:\.[0-9]{1,9})?(?:Z|[+-](?:0[0-9]|1[0-4]):[0-5][0-9])/) != nil
        else { throw ComponentAdapterError.invalid }
        formatter.formatOptions = text.contains(".") ? [.withInternetDateTime,.withFractionalSeconds] : [.withInternetDateTime]
        guard let stamp = formatter.date(from:text) else { throw ComponentAdapterError.invalid }
        return stamp
    }

    init(_ start: String, _ end: String, maximumDays: Int? = nil) throws {
        from = try Self.instant(start)
        until = try Self.instant(end)
        guard (start.count == 10) == (end.count == 10), until > from,
              maximumDays.map({ until.timeIntervalSince(from) <= Double($0 * 86400 + (start.count == 10 ? 0 : 3600)) }) != false
        else { throw ComponentAdapterError.invalid }
        self.start = start
        self.end = end
    }

    init(input: CJ, allowDefault: Bool, query: Bool) throws {
        guard let start = input["start"]?.stringValue, let end = input["end"]?.stringValue
        else { throw ComponentAdapterError.invalid }
        if allowDefault && start.isEmpty && end.isEmpty {
            let format = ISO8601DateFormatter()
            format.formatOptions = [.withFullDate]
            let now = Date()
            try self.init(format.string(from:now), format.string(from:now.addingTimeInterval(7*86400)))
        } else {
            try self.init(start, end, maximumDays:query ? 31 : 366)
        }
    }

    init(event: CJ) throws {
        func value(_ key: String) throws -> String {
            guard let point = event[key], (point["date"] == nil) != (point["dateTime"] == nil),
                  let value = (point["date"] ?? point["dateTime"])?.stringValue,
                  (point["date"] != nil) == (value.count == 10) else { throw ComponentAdapterError.invalid }
            return value
        }
        try self.init(value("start"),value("end"))
    }

    func payload(zone: String) throws -> [String:CJ] {
        guard zone.isEmpty || TimeZone(identifier:zone) != nil else { throw ComponentAdapterError.invalid }
        func point(_ stamp: String) -> CJ {
            if day { return .object(["date":.string(stamp)]) }
            var result: [String:CJ] = ["dateTime":.string(stamp)]
            if !zone.isEmpty { result["timeZone"] = .string(zone) }
            return .object(result)
        }
        return ["start":point(start),"end":point(end)]
    }
}

struct GoogleCalendarEvent: Sendable {
    let id, version, role, title, series, zone, response: String
    let guests: Int
    let time: GoogleInterval
    let email: String?
    let tag: String?
    let master: Bool
    let resource: String

    static func identifier(_ id: String?) throws -> String {
        guard let id, id.wholeMatch(of:/[A-Za-z0-9_-]{1,512}/) != nil else { throw ComponentAdapterError.invalid }
        return id
    }

    init(_ raw: CJ, resource: String, agent: Bool, binding: String = "", editable: Bool = true) throws {
        self.resource = resource
        id = try Self.identifier(raw["id"]?.stringValue)
        guard raw["status"] == .string("confirmed") || raw["status"] == .string("tentative"),
              raw["attendees"] == nil || raw["attendees"]?.arrayValue != nil,
              raw["summary"] == nil || raw["summary"]?.stringValue != nil
        else { throw ComponentAdapterError.invalid }
        title = raw["summary"]?.stringValue ?? ""
        guard title.utf8.count <= 1024 else { throw ComponentAdapterError.limit }
        time = try GoogleInterval(event:raw)
        zone = raw["start"]?["timeZone"]?.stringValue ?? ""
        master = !(raw["recurrence"]?.arrayValue ?? []).isEmpty
        if let parent = raw["recurringEventId"] {
            guard !master else { throw ComponentAdapterError.invalid }
            series = try Self.identifier(parent.stringValue)
        } else { series = master ? id : "" }
        let attendees = raw["attendees"]?.arrayValue ?? []
        var count = 0
        for attendee in attendees {
            guard attendee.objectValue != nil, let other = (attendee["additionalGuests"] ?? .int(0)).intValue,
                  (0...10000).contains(other) else { throw ComponentAdapterError.invalid }
            if attendee["organizer"] != .bool(true) { count += 1 + other }
        }
        guests = count
        let me = attendees.filter { $0["self"] == .bool(true) }
        email = me.count == 1 ? me.first?["email"]?.stringValue : nil
        response = me.first?["responseStatus"]?.stringValue ?? ""
        let canChange = editable && raw["locked"] != .bool(true) && raw["attendeesOmitted"] != .bool(true)
            && (raw["eventType"] == nil || ["default","DEFAULT"].contains(raw["eventType"]?.stringValue ?? ""))
        if canChange && raw["organizer"]?["self"] == .bool(true) { role = "organizer" }
        else if canChange && email != nil { role = "attendee" }
        else { role = "reader" }
        if agent {
            guard let modified = raw["updated"]?.stringValue, !modified.isEmpty else { throw ComponentAdapterError.invalid }
            tag = nil
        } else {
            guard let etag = raw["etag"]?.stringValue, etag.wholeMatch(of:/"[A-Za-z0-9_.:-]{1,150}"/) != nil
            else { throw ComponentAdapterError.invalid }
            tag = etag
        }
        // Pin all observed properties for MCP, where no conditional write is available.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        version = ComponentAdapterHost.digest(try encoder.encode([.string(binding),.string(resource),.string(id),tag.map(CJ.string) ?? raw] as [CJ]))
    }

    var row: CJ {
        .object(["source":.string("Google Calendar"),"resource":.string(resource),"id":.string(id),
                 "version":.string(version),"title":.string(title),"start":.string(time.start),"end":.string(time.end),
                 "allDay":.bool(time.day),"zone":.string(zone),"series":.string(series),"master":.bool(master),
                 "role":.string(role),"guests":.int(guests),"response":.string(response),
                 "canMove":.bool(role == "organizer"),"canReply":.bool(role == "attendee")])
    }

    func check(_ input: CJ, reply: Bool) throws {
        guard role == (reply ? "attendee" : "organizer") else { throw ComponentAdapterError.denied }
        guard input["id"] == .string(id), input["version"] == .string(version),
              input["guests"] == .int(guests), input["scope"] == .string(master ? "series" : "single"),
              input["title"] == .string(title), input["previousStart"] == .string(time.start),
              input["previousEnd"] == .string(time.end), input["notify"] == .string("all")
        else { throw ComponentAdapterError.conflict }
    }
}
