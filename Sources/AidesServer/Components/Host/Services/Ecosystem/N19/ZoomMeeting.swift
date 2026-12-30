import AidesCore
import Foundation

struct ZoomOwner: Sendable {
    let account, user: String

    init(_ subject: String) throws {
        let parts = subject.components(separatedBy: ":")
        guard parts.count == 2, parts.allSatisfy({ $0.wholeMatch(of: /[a-zA-Z0-9_-]{1,128}/) != nil }) else {
            throw ComponentAdapterError.denied
        }
        account = parts[0]
        user = parts[1]
    }

    func check(_ value: CJ) throws {
        guard value["status"] == .string("active"), value["account_id"] == .string(account),
              value["id"] == .string(user) else { throw ComponentAdapterError.denied }
    }
}

enum ZoomTime {
    static func parse(_ text: String) throws -> Date {
        guard text.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(Z|[+-][0-9]{2}:[0-9]{2})/) != nil,
              let date = ISO8601DateFormatter().date(from:text) else { throw ComponentAdapterError.invalid }
        return date
    }

    // Reject normalized invalid dates, skipped wall times and a missing or
    // mismatched offset. The two sides of a DST fold stay distinguishable.
    static func proposed(_ text: String, zone: String, from: Date?, now: Date) throws -> Date {
        guard let location = TimeZone(identifier:zone) else { throw ComponentAdapterError.invalid }
        let result: Date
        if text == "+30", let from {
            result = from.addingTimeInterval(1800)
        } else {
            result = try parse(text)
            let formatter = ISO8601DateFormatter()
            formatter.timeZone = location
            let expected = text.hasSuffix("+00:00") ? String(text.dropLast(6)) + "Z" : text
            guard formatter.string(from:result) == expected else { throw ComponentAdapterError.invalid }
        }
        guard result > now, result != from else { throw ComponentAdapterError.conflict }
        return result
    }
}

struct ZoomMeeting: Sendable {
    let id, host, topic, zone, uuid: String
    let start: Date?
    let kind, minutes: Int

    static func number(_ value: CJ?) throws -> String {
        let text = value?.stringValue ?? value?.intValue.map { String($0) } ?? ""
        guard text.wholeMatch(of: /[1-9][0-9]{8,10}/) != nil else { throw ComponentAdapterError.invalid }
        return text
    }

    static func safe(_ text: String, limit: Int) throws -> String {
        guard text.utf8.count <= limit, !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              !text.contains(where:{ $0.isNewline }), ModelContent.classify(text) != .credential else {
            throw ComponentAdapterError.denied
        }
        // The shared classifier covers assignments (including alphabetic values) and tokens.
        // Invites can also carry a join link, Zoom parameters or a code without a colon.
        let lower = text.precomposedStringWithCompatibilityMapping.lowercased()
            .replacingOccurrences(of: #"[\p{Cf}\\]"#, with:"", options:.regularExpression)
        guard !["://", "zoom.us/", "zoom.com/"].contains(where:{ lower.contains($0) }),
              lower.firstMatch(of: /(?:pwd|zak)\s*[:=]/) == nil,
              lower.firstMatch(of: #/(?:passcode|password|口令|密码)(?:\s+["']?[a-z0-9_+./-]*)?\d/#) == nil else {
            throw ComponentAdapterError.denied
        }
        return text
    }

    init(_ item: CJ, owner: ZoomOwner) throws {
        guard item["host_id"] == .string(owner.user),
              item["account_id"] == nil || item["account_id"] == .string(owner.account) else {
            throw ComponentAdapterError.denied
        }
        host = owner.user
        id = try Self.number(item["id"])
        topic = try Self.safe(item.field("topic"), limit:512)
        uuid = try item.field("uuid")
        guard uuid.wholeMatch(of: #/[A-Za-z0-9_+/-]{1,128}={0,2}/#) != nil,
              let type = item["type"]?.intValue, [1,2,3,8].contains(type) else { throw ComponentAdapterError.invalid }
        kind = type
        zone = item["timezone"]?.stringValue ?? "UTC"
        minutes = item["duration"]?.intValue ?? 0
        start = try item["start_time"]?.stringValue.map(ZoomTime.parse)
        guard (0...1440).contains(minutes), TimeZone(identifier:zone) != nil,
              ![2,8].contains(kind) || start != nil else { throw ComponentAdapterError.invalid }
    }

    var row: CJ {
        .object(["id":.string(id), "host":.string(host), "topic":.string(topic), "zone":.string(zone),
                 "kind":.int(kind), "minutes":.int(minutes), "uuid":.string(uuid),
                 "start":.string(start?.ISO8601Format() ?? "")])
    }

    func checkSelection(_ input: CJ) throws {
        for field in ["id","host","topic","kind","zone","minutes"] where input[field] != row[field] {
            throw ComponentAdapterError.conflict
        }
        guard kind == 8 || (kind == 2 && input["start"] == row["start"] && input["uuid"] == row["uuid"]) else {
            throw ComponentAdapterError.conflict
        }
    }

    struct Slot: Sendable, Equatable {
        let id: String
        let start: Date
        var row: CJ { .object(["occurrence":.string(id), "start":.string(start.ISO8601Format())]) }
    }

    static func slots(_ body: CJ) throws -> [Slot] {
        guard let list = body["occurrences"]?.arrayValue, list.count <= 200 else { throw ComponentAdapterError.invalid }
        var seen = Set<String>()
        return try list.compactMap { item in
            let id = try item.field("occurrence_id")
            guard id.wholeMatch(of: /[0-9]{1,24}/) != nil, seen.insert(id).inserted else {
                throw ComponentAdapterError.invalid
            }
            if item["status"] == .string("deleted") { return nil }
            guard item["status"] == .string("available") else { throw ComponentAdapterError.invalid }
            return try Slot(id:id, start:ZoomTime.parse(item.field("start_time")))
        }.sorted { $0.start < $1.start }
    }
}
