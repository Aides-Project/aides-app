import AidesCore
import Foundation

/// Keep the provider's wall clock and zone together. An unknown zone is
/// displayable but is never interpreted as the workspace or device time.
struct GraphTaskTime {
    let display: String
    let instant: Date?

    private static let windows = [
        "Pacific Standard Time":"America/Los_Angeles", "Eastern Standard Time":"America/New_York",
        "Central Standard Time":"America/Chicago", "Mountain Standard Time":"America/Denver",
        "US Mountain Standard Time":"America/Phoenix", "Alaskan Standard Time":"America/Anchorage",
        "Hawaiian Standard Time":"Pacific/Honolulu", "Atlantic Standard Time":"America/Halifax",
        "Newfoundland Standard Time":"America/St_Johns", "China Standard Time":"Asia/Shanghai",
        "Tokyo Standard Time":"Asia/Tokyo", "Korea Standard Time":"Asia/Seoul",
        "Singapore Standard Time":"Asia/Singapore", "Taipei Standard Time":"Asia/Taipei",
        "India Standard Time":"Asia/Kolkata", "Arabian Standard Time":"Asia/Dubai",
        "W. Europe Standard Time":"Europe/Berlin", "GMT Standard Time":"Europe/London",
        "Central Europe Standard Time":"Europe/Budapest", "Romance Standard Time":"Europe/Paris",
        "AUS Eastern Standard Time":"Australia/Sydney", "New Zealand Standard Time":"Pacific/Auckland"
    ]

    init?(_ field: CJ?) throws {
        guard let field, field != .null else { return nil }
        let date = try field.field("dateTime"), name = try field.field("timeZone")
        guard date.wholeMatch(of:/[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,7})?/) != nil,
              name.wholeMatch(of:#/[A-Za-z0-9 _+.:/-]{1,100}/#) != nil,
              let civil = ISO8601DateFormatter().date(from:String(date.prefix(19)) + "Z")
        else { throw ComponentAdapterError.invalid }
        let utc = TimeZone.gmt
        var calendar = Calendar(identifier:.gregorian)
        calendar.timeZone = utc
        let parts: Set<Calendar.Component> = [.year,.month,.day,.hour,.minute,.second]
        let components = calendar.dateComponents(parts, from:civil)
        guard ISO8601DateFormatter().string(from:civil) == String(date.prefix(19)) + "Z" else {
            throw ComponentAdapterError.invalid
        }
        display = date + " (" + name + ")"
        guard let zone = TimeZone(identifier:Self.windows[name] ?? name) else { instant = nil; return }
        calendar.timeZone = zone
        // Resolve both occurrences of a fall-back hour. Without a provider
        // offset neither the earlier nor the later deadline is authoritative.
        let before = civil.addingTimeInterval(-86_400)
        let first = calendar.nextDate(after:before,matching:components,matchingPolicy:.strict,repeatedTimePolicy:.first)
        let last = calendar.nextDate(after:before,matching:components,matchingPolicy:.strict,repeatedTimePolicy:.last)
        let fraction = Double("0" + date.dropFirst(19)) ?? 0
        instant = first == last ? first?.addingTimeInterval(fraction) : nil
    }

    static func utc(_ text: String) throws -> CJ {
        let result = CJ.object(["dateTime":.string(text),"timeZone":.string("UTC")])
        guard text.count == 19, try Self(result)?.instant != nil else { throw ComponentAdapterError.invalid }
        return result
    }
}

struct GraphTask: Sendable {
    static let statuses = ["notStarted","inProgress","waitingOnOthers","deferred"]
    static let grades = ["low","normal","high"]
    static let fields = "id,title,status,importance,startDateTime,dueDateTime,isReminderOn,reminderDateTime,recurrence,lastModifiedDateTime"

    let raw: CJ
    let id: String
    let title: String
    let status: String
    let start: GraphTaskTime?
    let due: GraphTaskTime?
    let reminder: GraphTaskTime?
    let repeating: Bool
    var completed: Bool { status == "completed" }

    static func identifier(_ text: String) throws -> String {
        guard text.wholeMatch(of:/[A-Za-z0-9_+=-]{1,512}/) != nil else { throw ComponentAdapterError.invalid }
        return text
    }

    init(_ value: CJ) throws {
        raw = value
        id = try Self.identifier(value.field("id"))
        title = try value.field("title")
        status = try value.field("status")
        start = try GraphTaskTime(value["startDateTime"])
        due = try GraphTaskTime(value["dueDateTime"])
        reminder = try GraphTaskTime(value["reminderDateTime"])
        repeating = (value["recurrence"] ?? .null) != .null
        guard (1...1024).contains(title.count), !title.contains(where:\.isNewline),
              Self.statuses.contains(status) || status == "completed",
              Self.grades.contains(try value.field("importance")),
              let on = value["isReminderOn"]?.boolValue, !on || reminder != nil,
              !repeating || value["recurrence"]?.objectValue != nil,
              let stamp = value["lastModifiedDateTime"]?.stringValue, !stamp.isEmpty, stamp.count <= 64
        else { throw ComponentAdapterError.invalid }
    }

    func version(_ listVersion: String) throws -> String {
        // Collection and individual reads have different OData context URLs.
        let snapshot = raw.objectValue?.filter { !$0.key.hasPrefix("@") || $0.key == "@odata.etag" } ?? [:]
        return try TaskBasis.fingerprint([CJ.string(listVersion),.object(snapshot)])
    }

    func row(resource: String, listVersion: String, now: Date, filter: String) throws -> CJ? {
        let overdue = completed || due == nil ? false : due?.instant.map { $0 < now }
        switch filter {
        case "all": break
        case "overdue":
            guard let overdue else { throw ComponentAdapterError.unavailable }
            if !overdue { return nil }
        case "scheduled": if start == nil { return nil }
        case "undated": if due != nil { return nil }
        default: throw ComponentAdapterError.invalid
        }
        var row: [String:CJ] = [
            "resource":.string(resource),"source":.string("Microsoft To Do"),"id":.string(id),
            "title":.string(title),"version":.string(try version(listVersion)),
            "status":.string(status),"completed":.bool(completed),"repeating":.bool(repeating),
            "scheduled":.string(start?.display ?? ""),"deadline":.string(due?.display ?? ""),
            "reminder":.string(reminder?.display ?? "")
        ]
        row["importance"] = raw["importance"]
        row["reminderOn"] = raw["isReminderOn"]
        row["overdue"] = overdue.map(CJ.bool)
        return .object(row)
    }

    static func changes(_ input: CJ, previous: GraphTask?) throws -> [String:CJ] {
        let title = try input.field("title")
        guard title == title.trimmingCharacters(in:.whitespacesAndNewlines), (1...1024).contains(title.count),
              !title.contains(where:\.isNewline), title.rangeOfCharacter(from:.controlCharacters) == nil
        else { throw ComponentAdapterError.invalid }
        var changes: [String:CJ] = [:]
        if title != previous?.title { changes["title"] = .string(title) }
        for (key,allowed) in [("importance",grades),("status",statuses)] {
            guard let option = input[key]?.stringValue, option != "keep" else { continue }
            guard allowed.contains(option) else { throw ComponentAdapterError.invalid }
            if key == "status", previous?.completed == true { throw ComponentAdapterError.conflict }
            if previous?.raw[key] != .string(option) { changes[key] = .string(option) }
        }
        for (field,key) in [("startUTC","startDateTime"),("deadlineUTC","dueDateTime"),("reminderUTC","reminderDateTime")] {
            guard let value = input[field]?.stringValue, !value.isEmpty else { continue }
            changes[key] = try GraphTaskTime.utc(value)
            if field == "reminderUTC" { changes["isReminderOn"] = .bool(true) }
        }
        guard !changes.isEmpty else { throw ComponentAdapterError.invalid }
        return changes
    }

    func verify(_ changes: [String:CJ]) throws {
        for (key,expected) in changes {
            if key.hasSuffix("DateTime") {
                guard let actual = try GraphTaskTime(raw[key])?.instant,
                      try GraphTaskTime(expected)?.instant == actual else { throw ComponentAdapterError.unknown }
            } else if raw[key] != expected { throw ComponentAdapterError.unknown }
        }
    }
}
