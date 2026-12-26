import AidesCore
import Foundation

struct SentryIssue: Sendable {
    let id: String
    let fields: [String:CJ]

    static func instant(_ field: CJ?) throws -> Date {
        guard let raw = field?.stringValue,
              raw.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,9})?(?:Z|[+-][0-9]{2}:[0-9]{2})/) != nil,
              let date = try? Date(raw, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: raw.contains(".")))
        else { throw ComponentAdapterError.invalid }
        return date
    }

    static func validate(_ row: CJ, scope: SentryScope) throws {
        try scope.validateOwnership(row)
        // The issue endpoints must positively identify their project even
        // when a second, matching projectID is present.
        guard row["project"] != nil,
              row["environment"].map({ $0 == .string(scope.environment) }) ?? true,
              row["matchingEventEnvironment"].map({ $0 == .null || $0 == .string(scope.environment) }) ?? true,
              row["status"] == .string("unresolved"),
              row["issueCategory"].map({ $0 == .string("error") }) ?? true,
              scope.version == nil || row["firstRelease"] == nil ||
                row["firstRelease"]?["version"]?.stringValue == scope.version
        else { throw ComponentAdapterError.denied }
    }

    init(_ row: CJ, scope: SentryScope) throws {
        try Self.validate(row, scope: scope)
        guard let id = row["id"]?.stringValue, SentryScope.validID(id),
              let countText = row["count"]?.stringValue, let count = Int(countText),
              String(count) == countText, (0...9007199254740991).contains(count)
        else { throw ComponentAdapterError.invalid }
        let first = try Self.instant(row["firstSeen"]), last = try Self.instant(row["lastSeen"])
        guard last >= first else { throw ComponentAdapterError.invalid }
        let kind: String
        switch row["substatus"]?.stringValue {
        case "new": kind = "new"
        case "regressed", "regression": kind = "regression"
        case "ongoing": kind = "ongoing"
        default: kind = "unknown"
        }
        self.id = id
        fields = [
            "id": .string(id), "kind": .string(kind), "count": .int(count),
            "firstSeen": .string(first.ISO8601Format()), "lastSeen": .string(last.ISO8601Format()),
            "link": .string("https://sentry.io/organizations/\(scope.org)/issues/\(id)/")
        ]
    }
}
