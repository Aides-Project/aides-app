import AidesCore
import Foundation

/// IDs are meaningful only inside the authenticated portal. Never treat a
/// pipeline label, owner name, or a contact's display name as an identifier.
struct HubSpotScope: Sendable {
    enum Operation: String, CaseIterable, Sendable {
        case pipelines, stages, deals, contacts, activities, tasks, followup, due

        var inputs: Set<String> {
            switch self {
            case .pipelines, .due: ["resource"]
            case .stages: ["resource", "pipeline"]
            case .deals: ["resource", "pipeline", "owner", "stage", "start", "end", "page"]
            case .contacts, .tasks: ["resource", "pipeline", "deal", "page"]
            case .activities: ["resource", "pipeline", "deal"]
            case .followup: ["resource", "pipeline", "owner", "stage", "page"]
            }
        }

        var route: ServiceRoute {
            let origin = "https://mcp.hubspot.com"
            return ServiceRoute(profile: "hubspot", operation: rawValue, action: "read", origin: origin,
                endpoint: .official(origin), methods: ["oauth"], scopes: ["read"],
                callers: self == .due ? ["view", "widget"] : ["view"], inputs: inputs, uses: [.display])
        }
    }

    let operation: Operation
    let portal: String
    let pipeline: String?
    let stage: String?
    let owner: String?
    let deal: String?
    let page: Int
    let now: Date
    let period: DateInterval?

    init(operation: String, caller: String, subject: String, selector: String?, input: CJ, now: Date) throws {
        guard let op = Operation(rawValue: operation), op.route.callers.contains(caller),
              let selector, Self.record(selector), let fields = input.objectValue,
              op.inputs.isSuperset(of: fields.keys), input["resource"] == .string(selector),
              subject.wholeMatch(of: /[1-9][0-9]{0,18}:[1-9][0-9]{0,18}/) != nil,
              subject.hasPrefix(selector + ":") else { throw ComponentAdapterError.denied }
        self.operation = op
        self.now = now
        portal = selector

        func value(_ key: String, valid: (String) -> Bool) throws -> String? {
            guard let field = input[key], field != .string("") else { return nil }
            guard let text = field.stringValue, valid(text) else { throw ComponentAdapterError.invalid }
            return text
        }
        pipeline = try value("pipeline", valid: Self.key)
        stage = try value("stage", valid: Self.key)
        owner = try value("owner", valid: Self.record)
        deal = try value("deal", valid: Self.record)
        guard !op.inputs.contains("pipeline") || pipeline != nil,
              !op.inputs.contains("deal") || deal != nil else { throw ComponentAdapterError.invalid }
        if let supplied = input["page"] {
            guard let n = supplied.intValue, (1...5).contains(n), supplied == .int(n)
            else { throw ComponentAdapterError.invalid }
            page = n
        } else { page = 1 }

        func day(_ text: String) -> Date? {
            guard text.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil,
                  let parsed = try? Date(text + "T00:00:00Z", strategy: .iso8601),
                  parsed.ISO8601Format().prefix(10) == text else { return nil }
            return parsed
        }
        if op == .followup {
            var calendar = Calendar(identifier: .iso8601)
            calendar.timeZone = .gmt
            guard let week = calendar.dateInterval(of: .weekOfYear, for: now) else { throw ComponentAdapterError.invalid }
            period = week
        } else if (input["start"] ?? .string("")) != .string("") || (input["end"] ?? .string("")) != .string("") {
            guard let first = input["start"]?.stringValue.flatMap(day),
                  let last = input["end"]?.stringValue.flatMap(day),
                  first <= last, last.timeIntervalSince(first) <= 365 * 86400 else { throw ComponentAdapterError.invalid }
            period = DateInterval(start: first, end: last.addingTimeInterval(86400))
        } else { period = nil }
    }

    static func record(_ id: String) -> Bool { id.wholeMatch(of: /[1-9][0-9]{0,18}/) != nil }
    static func key(_ id: String) -> Bool { id.wholeMatch(of: /[A-Za-z0-9_-]{1,64}/) != nil }

    func result(_ rows: [CJ], status: String? = nil, more: Bool = false) throws -> CJ {
        var out: [String: CJ] = [
            "source": .string("HubSpot"), "resource": .string(portal), "asOf": .string(now.ISO8601Format()),
            "page": .int(page), "status": .string(status ?? (more || page > 1 ? "partial" : rows.isEmpty ? "empty" : "ok"))
        ]
        if more, page < 5 { out["next"] = .int(page + 1) }
        if let period {
            out["start"] = .string(String(period.start.ISO8601Format().prefix(10)))
            out["end"] = .string(String(period.end.addingTimeInterval(-1).ISO8601Format().prefix(10)))
        }
        out["summary"] = .array([.object(out)])
        out["items"] = .array(rows)
        let result = CJ.object(out)
        guard try JSONEncoder().encode(result).count <= 32_000 else { throw ComponentAdapterError.limit }
        return result
    }
}
