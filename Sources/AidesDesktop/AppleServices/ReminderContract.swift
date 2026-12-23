import AidesCore
import CryptoKit
import Foundation

/// Opaque handles are reproducible after relaunch, but not portable between
/// grants. EventKit identifiers never enter component data or receipts.
struct SystemReminderList: Equatable, Sendable {
    let sourceID: String
    let listID: String
    let source: String
    let title: String
    let writable: Bool

    private static func digest(_ fields: [String]) -> String {
        var hash = SHA256()
        for field in fields {
            hash.update(data: Data("\(field.utf8.count):".utf8))
            hash.update(data: Data(field.utf8))
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func resource(_ call: AppleInvocation) -> String {
        Self.digest([call.profile, call.workspace.uuidString, call.target.uuidString,
                     call.area.uuidString, call.component, call.installation.uuidString,
                     call.binding.uuidString, call.generation.uuidString, sourceID, listID])
    }

    func handle(_ call: AppleInvocation, _ nativeID: String) -> String {
        Self.digest([call.resource, nativeID])
    }

    func revision(_ call: AppleInvocation, _ record: SystemReminderRecord) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return Self.digest([call.resource, try encoder.encode(record).base64EncodedString()])
    }

    func label(_ call: AppleInvocation) -> String {
        func display(_ string: String) -> String {
            let safe = string.components(separatedBy: .controlCharacters).joined(separator: " ")
            return String(decoding: safe.utf8.prefix(110), as: UTF8.self)
        }
        return "\(display(source)) · \(display(title)) · \(resource(call).prefix(6))"
    }
}

struct SystemReminderRecord: Sendable, Encodable, Equatable {
    var nativeID: String
    var values: SystemReminderValues
    var completed = false
    var modified: Date?
    var complex = false

    func projection(_ call: AppleInvocation, in list: SystemReminderList) throws -> ComponentJSON {
        .object([
            "id": .string(list.handle(call, nativeID)),
            "revision": .string(try list.revision(call, self)),
            "title": .string(String(decoding: values.title.utf8.prefix(512), as: UTF8.self)),
            "status": .string(completed ? "done" : "pending"),
            "date": .string(values.due.date), "time": .string(values.due.time),
            "zone": .string(values.due.zone), "priority": .number(Double(values.priority)),
            "alarm": .string(values.alarm?.ISO8601Format() ?? ""),
            "minutesBefore": .number(Double(values.minutesBefore)),
            "frequency": .string(values.frequency), "interval": .number(Double(values.interval)),
            "pending": .bool(!completed), "done": .bool(completed),
            "simple": .bool(!complex && values.title.utf8.count <= 512),
            "complex": .bool(complex || values.title.utf8.count > 512)
        ])
    }
}

struct SystemReminderDue: Equatable, Encodable, Sendable {
    var date = ""
    var time = ""
    var zone = ""

    // EventKit requires a Gregorian calendar and uses absent time components
    // for date-only reminders. Never turn a floating day into UTC midnight.
    func components() throws -> DateComponents? {
        if date.isEmpty && time.isEmpty && zone.isEmpty { return nil }
        guard date.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil,
              let year = Int(date.prefix(4)), year > 0,
              let month = Int(date.dropFirst(5).prefix(2)), let day = Int(date.suffix(2))
        else { throw AppleFailure.invalid }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        var result = DateComponents(calendar: calendar, year: year, month: month, day: day)
        guard result.isValidDate(in: calendar) else { throw AppleFailure.invalid }
        if time.isEmpty && zone.isEmpty { return result }
        guard time.wholeMatch(of: /[0-9]{2}:[0-9]{2}/) != nil,
              let hour = Int(time.prefix(2)), let minute = Int(time.suffix(2)),
              zone == "UTC" || TimeZone.knownTimeZoneIdentifiers.contains(zone),
              let tz = TimeZone(identifier: zone) else { throw AppleFailure.invalid }
        calendar.timeZone = tz
        result.calendar = calendar
        result.timeZone = tz
        result.hour = hour
        result.minute = minute
        result.second = 0
        guard result.isValidDate(in: calendar), let instant = calendar.date(from: result) else {
            throw AppleFailure.invalid
        }
        let first = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: instant,
                                  matchingPolicy: .strict, repeatedTimePolicy: .first)
        let last = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: instant,
                                 matchingPolicy: .strict, repeatedTimePolicy: .last)
        guard first == instant && last == instant else { throw AppleFailure.invalid }
        return result
    }
}

struct SystemReminderValues: Equatable, Encodable, Sendable {
    var title = ""
    var priority = 0
    var due = SystemReminderDue()
    var alarm: Date?
    var minutesBefore = -1
    var frequency = "none"
    var interval = 1
}

struct SystemReminderInput: Sendable {
    let call: AppleInvocation
    private let fields: [String: ComponentJSON]
    var id: String { fields["id"]?.stringValue ?? "" }
    var status: String { fields["status"]?.stringValue ?? "pending" }
    var search: String { fields["search"]?.stringValue ?? "" }
    var offset: Int { fields["offset"]?.intValue ?? 0 }
    var limit: Int { fields["limit"]?.intValue ?? 50 }

    init(_ call: AppleInvocation) throws {
        guard call.profile == "apple.reminders", !call.authorization,
              let route = AppleRoute.resolve(profile: call.profile, operation: call.operation),
              route.callers.contains(call.caller), route.requiresApproval == call.mutation,
              !call.mutation || call.approver != nil, route.accepts(input: call.input),
              let fields = call.input.objectValue else { throw AppleFailure.unauthorized }
        self.call = call
        self.fields = fields
        let keys = Set(fields.keys)
        let edit: Set<String> = ["title", "priority", "date", "time", "zone", "alarm", "minutesBefore", "frequency", "interval"]
        let target: Set<String> = ["id", "revision", "expectedTitle"]
        func isDigest(_ key: String) -> Bool {
            fields[key]?.stringValue?.wholeMatch(of: /[0-9a-f]{64}/) != nil
        }
        switch call.operation {
        case "list":
            guard keys.isSubset(of: ["search", "status", "offset", "limit"]),
                  ["pending", "done", "all"].contains(status),
                  (0...1_000_000).contains(offset), (1...100).contains(limit),
                  search.utf8.count <= 256 else { throw AppleFailure.invalid }
        case "get":
            guard keys == ["id"], isDigest("id") else { throw AppleFailure.invalid }
        case "create":
            guard keys.isSubset(of: edit), keys.contains("title") else { throw AppleFailure.invalid }
        default:
            guard target.isSubset(of: keys), isDigest("id"), isDigest("revision"),
                  call.operation == "update" ? keys.isSubset(of: edit.union(target)) && keys != target : keys == target
            else { throw AppleFailure.invalid }
        }
        for (key, value) in fields {
            if ["offset", "limit", "priority", "interval", "minutesBefore"].contains(key) {
                guard value.intValue != nil else { throw AppleFailure.invalid }
            } else {
                guard let string = value.stringValue, string.utf8.count <= 512,
                      !string.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
                else { throw AppleFailure.invalid }
            }
        }
    }

    func verify(_ record: SystemReminderRecord, in list: SystemReminderList) throws {
        guard id == list.handle(call, record.nativeID),
              fields["revision"] == .string(try list.revision(call, record)),
              fields["expectedTitle"] == .string(record.values.title)
        else { throw AppleFailure.conflict }
        if call.operation == "complete" && record.completed || call.operation == "reopen" && !record.completed {
            throw AppleFailure.conflict
        }
    }

    func editing(_ record: SystemReminderRecord?) throws -> SystemReminderValues {
        var value = record?.values ?? SystemReminderValues()
        if let title = fields["title"]?.stringValue {
            guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AppleFailure.invalid }
            value.title = title
        }
        if let priority = fields["priority"]?.intValue {
            guard (0...9).contains(priority) else { throw AppleFailure.invalid }
            value.priority = priority
        }
        let temporal = ["date", "time", "zone", "alarm", "minutesBefore", "frequency", "interval"]
        guard temporal.contains(where: { fields[$0] != nil }) else { return value }
        guard record?.complex != true else { throw AppleFailure.unsupported }
        if fields["date"] != nil || fields["time"] != nil || fields["zone"] != nil {
            guard let date = fields["date"]?.stringValue else { throw AppleFailure.invalid }
            value.due = .init(date: date, time: fields["time"]?.stringValue ?? "", zone: fields["zone"]?.stringValue ?? "")
            if let components = try value.due.components(), components.timeZone == .gmt {
                value.due.zone = "UTC"
            }
        }
        if fields["alarm"] != nil || fields["minutesBefore"] != nil {
            let alarm = fields["alarm"]?.stringValue ?? ""
            value.alarm = nil
            value.minutesBefore = fields["minutesBefore"]?.intValue ?? -1
            if !alarm.isEmpty {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.isLenient = false
                formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssXXXXX"
                guard alarm.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(Z|[+-][0-9]{2}:[0-9]{2})/) != nil,
                      let instant = formatter.date(from: alarm) else { throw AppleFailure.invalid }
                value.alarm = instant
            }
        }
        if fields["frequency"] != nil || fields["interval"] != nil {
            guard let frequency = fields["frequency"]?.stringValue,
                  ["none", "daily", "weekly", "monthly", "yearly"].contains(frequency)
            else { throw AppleFailure.invalid }
            value.frequency = frequency
            value.interval = fields["interval"]?.intValue ?? 1
        }
        guard (-1...525_600).contains(value.minutesBefore),
              value.minutesBefore < 0 || !value.due.time.isEmpty && value.alarm == nil,
              (1...365).contains(value.interval),
              value.frequency == "none" ? value.interval == 1 : !value.due.date.isEmpty && value.alarm == nil
        else { throw AppleFailure.invalid }
        return value
    }
}
