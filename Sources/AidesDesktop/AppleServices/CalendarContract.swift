import AidesCore
import CryptoKit
import Foundation

/// Scope every reference to one grant. A rename also invalidates the
/// selection, so the source name shown for approval can never go stale.
struct EventCalendar: Sendable, Equatable {
    let sourceID: String
    let calendarID: String
    let source: String
    let title: String
    let writable: Bool

    static let virtual = Self(sourceID: "", calendarID: "", source: "", title: "", writable: true)
    static let operations = ["list", "get", "create", "update", "delete"]

    static func digest(_ fields: [String]) -> String {
        var hash = SHA256()
        for field in fields {
            hash.update(data: Data("\(field.utf8.count):".utf8))
            hash.update(data: Data(field.utf8))
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func reference(_ call: AppleInvocation, actions: Set<String>) -> String {
        let mask = Self.operations.map { actions.contains($0) ? "1" : "0" }.joined()
        let scope = [call.workspace, call.target, call.area, call.installation, call.binding, call.generation]
        return mask + "." + Self.digest(scope.map(\.uuidString) + [
            call.component, call.profile, mask, sourceID, calendarID, source, title
        ])
    }

    static func actions(_ resource: String) throws -> Set<String> {
        let mask = resource.prefix(operations.count)
        guard mask.count == operations.count, mask.allSatisfy({ $0 == "0" || $0 == "1" })
        else { throw AppleFailure.revoked }
        return Set(zip(operations, mask).compactMap { $1 == "1" ? $0 : nil })
    }
}

struct EventSchedule: Equatable, Sendable {
    let start: Date
    let end: Date
    let zone: TimeZone
    let allDay: Bool

    // EventKit represents floating all-day dates at device-local midnight.
    // Preserve the requested civil dates, even across daylight-saving changes.
    func floating(in destination: TimeZone) throws -> Self {
        guard allDay else { return self }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        func convert(_ date: Date) throws -> Date {
            let civil = calendar.dateComponents([.year, .month, .day], from: date)
            var target = calendar
            target.timeZone = destination
            guard let midnight = target.date(from: civil),
                  target.dateComponents([.year, .month, .day], from: midnight) == civil
            else { throw AppleFailure.invalid }
            return midnight
        }
        return try Self(start: convert(start), end: convert(end), zone: destination, allDay: true)
    }

    static func timestamp(_ date: Date) -> String {
        date.formatted(.iso8601)
    }

    static func instant(_ text: String, zone: TimeZone? = nil) throws -> Date {
        guard text.utf8.count <= 25,
              text.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(Z|[+-][0-9]{2}:[0-9]{2})/) != nil,
              let date = try? Date.ISO8601FormatStyle().parse(text)
        else { throw AppleFailure.invalid }
        let offset: Int
        if text.hasSuffix("Z") {
            offset = 0
        } else {
            let suffix = text.suffix(6)
            guard let hour = Int(suffix.dropFirst().prefix(2)), let minute = Int(suffix.suffix(2)),
                  hour <= 14, minute < 60 else { throw AppleFailure.invalid }
            offset = (hour * 60 + minute) * (suffix.first == "-" ? -60 : 60)
            guard abs(offset) <= 14 * 3600, zone == nil || zone?.secondsFromGMT(for: date) == offset
            else { throw AppleFailure.invalid }
        }
        // Foundation may normalize invalid local dates. Require a round trip.
        guard timestamp(date.addingTimeInterval(Double(offset))).prefix(19) == text.prefix(19)
        else { throw AppleFailure.invalid }
        return date
    }
}

struct EventChanges: Sendable {
    var title: String?
    var location: String?
    var notes: String?
    var alarmMinutes: Int?
    var schedule: EventSchedule?
    var frequency: Frequency?
    var count: Int?

    enum Frequency: String, Sendable { case daily, weekly, monthly, yearly }
}

struct EventPreview: Sendable {
    let id: String
    let revision: String
    let title: String
    let start: Date
    let end: Date
    let zone: String
    let allDay: Bool
    let future: Bool
}

enum EventRequest: Sendable {
    case empty
    case list(Date, Date, String, Int, Int)
    case get(String, Date)
    case create(EventChanges)
    case update(EventPreview, EventChanges)
    case delete(EventPreview)

    init(_ call: AppleInvocation) throws {
        guard call.profile == "apple.calendar", !call.authorization,
              let route = AppleRoute.resolve(profile: call.profile, operation: call.operation),
              route.callers.contains(call.caller), route.requiresApproval == call.mutation,
              !call.mutation || call.approver != nil, route.accepts(input: call.input),
              var fields = call.input.objectValue else { throw AppleFailure.invalid }

        func text(_ key: String, _ limit: Int, multiline: Bool = false) throws -> String {
            guard let value = fields.removeValue(forKey: key)?.stringValue, value.utf8.count <= limit,
                  value.unicodeScalars.allSatisfy({
                      !CharacterSet.controlCharacters.contains($0) || multiline && "\n\t\r".unicodeScalars.contains($0)
                  })
            else { throw AppleFailure.invalid }
            return value
        }
        func flag(_ key: String) throws -> Bool {
            guard let value = fields.removeValue(forKey: key)?.boolValue else { throw AppleFailure.invalid }
            return value
        }
        func integer(_ key: String, _ range: ClosedRange<Int>) throws -> Int {
            guard let value = fields.removeValue(forKey: key)?.intValue, range.contains(value)
            else { throw AppleFailure.invalid }
            return value
        }
        func interval(_ zone: TimeZone?) throws -> (Date, Date) {
            let start = try text("start", 25), end = try text("end", 25)
            if zone == nil, start.utf8.count == 10, end.utf8.count == 10 {
                let utc = TimeZone.gmt
                let civil = try EventSchedule(start: EventSchedule.instant(start + "T00:00:00Z"),
                                              end: EventSchedule.instant(end + "T00:00:00Z"),
                                              zone: utc, allDay: true)
                guard civil.start < civil.end, civil.end.timeIntervalSince(civil.start) <= 366 * 86400
                else { throw AppleFailure.invalid }
                let local = try civil.floating(in: .current)
                return (local.start, local.end)
            }
            let from = try EventSchedule.instant(start, zone: zone)
            let to = try EventSchedule.instant(end, zone: zone)
            guard from < to, to.timeIntervalSince(from) <= 366 * 86400 else { throw AppleFailure.invalid }
            return (from, to)
        }
        func changes(creating: Bool) throws -> EventChanges {
            guard !fields.isEmpty else { throw AppleFailure.invalid }
            var edit = EventChanges()
            if creating || fields["title"] != nil {
                let title = try text("title", 512)
                guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AppleFailure.invalid }
                edit.title = title
            }
            if creating || fields["start"] != nil {
                let name = try text("timeZone", 128)
                guard name == "UTC" || TimeZone.knownTimeZoneIdentifiers.contains(name),
                      let zone = TimeZone(identifier: name) else { throw AppleFailure.invalid }
                let (start, end) = try interval(zone)
                let allDay = try flag("allDay")
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = zone
                guard !allDay || (calendar.startOfDay(for: start) == start && calendar.startOfDay(for: end) == end)
                else { throw AppleFailure.invalid }
                edit.schedule = EventSchedule(start: start, end: end, zone: zone, allDay: allDay)
            }
            if fields["location"] != nil { edit.location = try text("location", 512) }
            if fields["notes"] != nil { edit.notes = try text("notes", 8192, multiline: true) }
            if fields["alarmMinutes"] != nil { edit.alarmMinutes = try integer("alarmMinutes", -1...40320) }
            if creating, fields["frequency"] != nil {
                guard let frequency = try EventChanges.Frequency(rawValue: text("frequency", 10))
                else { throw AppleFailure.invalid }
                edit.frequency = frequency
                edit.count = try integer("count", 2...365)
            }
            return edit
        }
        switch call.operation {
        case "list":
            let query = try fields["query"] == nil ? "" : text("query", 256)
            let offset = try fields["offset"] == nil ? 0 : integer("offset", 0...10000)
            let limit = try fields["limit"] == nil ? 25 : integer("limit", 1...50)
            if fields == ["start": .string(""), "end": .string("")] {
                fields = [:]
                self = .empty
            } else {
                let (start, end) = try interval(nil)
                self = .list(start, end, query, offset, limit)
            }
        case "get":
            self = try .get(text("id", 64), EventSchedule.instant(text("start", 25)))
        case "create":
            self = try .create(changes(creating: true))
        case "update", "delete":
            let span = try text("span", 6)
            guard span == "this" || span == "future" else { throw AppleFailure.invalid }
            let preview = try EventPreview(id: text("id", 64), revision: text("revision", 64),
                title: text("currentTitle", 512), start: EventSchedule.instant(text("currentStart", 25)),
                end: EventSchedule.instant(text("currentEnd", 25)), zone: text("currentTimeZone", 128),
                allDay: flag("currentAllDay"), future: span == "future")
            self = try call.operation == "delete" ? .delete(preview) : .update(preview, changes(creating: false))
        default: throw AppleFailure.unsupported
        }
        guard fields.isEmpty else { throw AppleFailure.invalid }
    }
}
