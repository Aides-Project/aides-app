import AidesCore
import Foundation

/// A property is exactly the opaque identifier returned by sites.list. A domain,
/// a URL prefix and a nested prefix are separate grants, even on one host.
struct SearchConsoleScope: Sendable {
    static let routes: [ServiceRoute] = {
        func route(_ operation: String, _ inputs: Set<String>, callers: Set<String>) -> ServiceRoute {
            let agent = callers == ["agent"]
            return ServiceRoute(profile: agent ? "searchconsoleagent" : "searchconsole",
                operation: operation, action: "read", origin: ReportRead.console,
                endpoint: .official(ReportRead.console), methods: ["oauth"], scopes: ["read"],
                callers: callers, inputs: inputs, requiresResource: operation != "sites",
                uses: agent ? [.display, .localModel] : [.display])
        }
        let window: Set<String> = ["resource", "days", "endDate"]
        return [route("sites", ["page"], callers: ["view"]),
                route("report", window, callers: ["view", "widget"]),
                route("details", window.union(["page", "keyword"]), callers: ["view"]),
                route("compare", window, callers: ["agent"])]
    }()

    let site: String?
    let page: Int
    let keyword: String?
    let days: Int
    let endDate: String?
    let operation: String
    let caller: String

    static func allowed(_ site: String) -> Bool {
        site.utf8.count <= 512 && (try? ReportRead.target(site)) != nil
    }

    init(operation: String, profile: String, caller: String, local: Bool?, input: CJ,
         selector: String?, settings: CJ, subject: String, scopes: Set<String>) throws {
        guard let route = Self.routes.first(where: { $0.profile == profile && $0.operation == operation }),
              route.callers.contains(caller), caller != "agent" || local == true,
              subject != "oauth", subject.wholeMatch(of: /[A-Za-z0-9_-]{1,255}/) != nil,
              scopes == route.scopes, let fields = input.objectValue, route.inputs.isSuperset(of: fields.keys)
        else { throw ComponentAdapterError.denied }
        if route.requiresResource {
            guard let selector, Self.allowed(selector),
                  input["resource"]?.stringValue?.utf8.elementsEqual(selector.utf8) == true,
                  settings["resources"]?.strings.contains(where: { $0.utf8.elementsEqual(selector.utf8) }) == true
            else { throw ComponentAdapterError.denied }
        } else if selector != nil { throw ComponentAdapterError.denied }

        guard let page = (input["page"] ?? .int(1)).intValue, (1...100).contains(page),
              let days = (input["days"] ?? .int(7)).intValue, [7, 14, 28].contains(days),
              input["endDate"] == nil || input["endDate"]?.stringValue != nil
        else { throw ComponentAdapterError.invalid }
        if let filter = input["keyword"] {
            guard let value = filter.stringValue, (1...256).contains(value.utf8.count),
                  value == value.trimmingCharacters(in: .whitespacesAndNewlines),
                  value.rangeOfCharacter(from: .controlCharacters) == nil
            else { throw ComponentAdapterError.invalid }
        }
        self.site = selector
        self.page = page
        self.days = days
        self.endDate = input["endDate"]?.stringValue
        self.keyword = input["keyword"]?.stringValue
        self.operation = operation
        self.caller = caller
    }
}

/// Inclusive civil dates in the provider's Pacific time zone. Use calendar
/// days throughout, including when the offset changes between periods.
struct SearchConsoleWindow {
    static let zone = "America/Los_Angeles"
    let previousStart, previousEnd, currentStart, currentEnd: String

    private static var calendar: Calendar {
        var result = Calendar(identifier: .gregorian)
        result.timeZone = TimeZone(identifier: zone)!
        return result
    }

    private static func label(_ day: Date) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: day)
        return String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
    }

    static func parse(_ value: String) throws -> Date {
        let parts = value.split(separator: "-").compactMap { Int($0) }
        guard value.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil, parts.count == 3,
              let day = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])),
              label(day) == value else { throw ComponentAdapterError.invalid }
        return day
    }

    init(_ scope: SearchConsoleScope, now: Date) throws {
        let calendar = Self.calendar
        let today = calendar.startOfDay(for: now)
        guard let last = try scope.endDate.map(Self.parse) ?? calendar.date(byAdding: .day, value: -3, to: today),
              let age = calendar.dateComponents([.day], from: last, to: today).day, (1...366).contains(age)
        else { throw ComponentAdapterError.invalid }
        func subtract(_ days: Int) -> String {
            Self.label(calendar.date(byAdding: .day, value: -days, to: last)!)
        }
        previousStart = subtract(scope.days * 2 - 1)
        previousEnd = subtract(scope.days)
        currentStart = subtract(scope.days - 1)
        currentEnd = subtract(0)
    }
}
