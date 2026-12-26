import AidesCore
import Foundation

/// The checked Relay assigns one opaque subject per login chain. AccessLink
/// v4 doesn't return an account ID in its token response. Never use jti,
/// a display name, or an unrelated profile grant for identity.
struct PolarSelection: Sendable {
    static let origin = "https://www.polaraccesslink.com"
    static let root = origin + "/v4/data"
    static let routes = ["sleep", "training"].map { metric in
        ServiceRoute(profile: "polar", operation: metric, action: "read", origin: origin,
                     endpoint: .official(root), methods: ["oauth"], scopes: [metric], callers: ["view"],
                     inputs: metric == "sleep" ? ["resource","from","to"] : ["resource","from","to","heartRate"],
                     uses: [.display])
    }
    let metric: String
    let heartRate: Bool
    let from: String
    let to: String
    let days: [String]

    init(operation: String, input: CJ, caller: String, selector: String?, settings: CJ,
         subject: String, scopes: Set<String>, grant: DataPurposeGrant?) throws {
        guard let route = Self.routes.first(where: { $0.operation == operation }),
              route.callers.contains(caller), selector == operation, input["resource"] == .string(operation),
              subject.wholeMatch(of: /polar-[a-zA-Z0-9_-]{43}/) != nil,
              scopes.contains(operation), scopes.isSubset(of: ["sleep","training"]),
              settings["resources"]?.strings.contains(operation) == true,
              settings["resourcePurposes"] == nil ||
                settings["resourcePurposes"]?[operation]?.strings.contains("display") == true,
              grant?.allowed == [.display]
        else { throw ComponentAdapterError.denied }
        try route.requirePurposes(grant)
        guard let fields = input.objectValue, route.inputs.isSuperset(of: fields.keys),
              fields.values.allSatisfy({ $0.stringValue != nil }),
              ["yes","no"].contains(input["heartRate"]?.stringValue ?? "no"),
              let from = input["from"]?.stringValue, let to = input["to"]?.stringValue,
              let start = PolarTime.day(from), let end = PolarTime.day(to),
              let count = Int(exactly: end.timeIntervalSince(start) / 86_400), (1...90).contains(count)
        else { throw ComponentAdapterError.invalid }
        metric = operation
        heartRate = input["heartRate"] == .string("yes")
        self.from = from
        self.to = to
        // Polar windows use civil dates. UTC is only a counting axis here.
        days = (0...count).map { day in
            String(start.addingTimeInterval(Double(day * 86_400)).ISO8601Format().prefix(10))
        }
    }
}

enum PolarTime {
    static func day(_ text: String) -> Date? {
        guard text.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil,
              let date = try? Date(text + "T00:00:00Z", strategy: .iso8601),
              date.ISO8601Format().prefix(10) == text else { return nil }
        return date
    }

    /// Prefer the explicit UTC offset for elapsed time across a DST change.
    /// Training timestamps can be local without offset. In that case the
    /// parsed date is only for ordering UTC revisions, never elapsed time.
    static func timestamp(_ text: String, offsetRequired: Bool) throws -> Date {
        guard text.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}T(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](?:\.[0-9]{1,9})?(?:Z|[+-](?:(?:0[0-9]|1[0-3]):[0-5][0-9]|14:00))?/) != nil,
              day(String(text.prefix(10))) != nil else { throw ComponentAdapterError.invalid }
        let zoned = text.hasSuffix("Z") || text.dropFirst(19).contains("+") || text.dropFirst(19).contains("-")
        guard zoned || !offsetRequired,
              let result = try? Date(zoned ? text : text + "Z",
                                    strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: text.contains(".")))
        else { throw ComponentAdapterError.invalid }
        return result
    }
}
