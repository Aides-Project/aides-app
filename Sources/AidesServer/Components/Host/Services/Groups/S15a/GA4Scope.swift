import AidesCore
import Foundation

/// The Analytics account is a tenant. Its ID and the property ID together
/// identify a grant, even if a property later moves to another account.
struct GA4Scope: Sendable {
    static let origin = "https://analyticsdata.googleapis.com"
    static let routes: [ServiceRoute] = [
        .init(profile: "ga4", operation: "properties", action: "read", origin: origin, endpoint: .official(origin),
              methods: ["oauth"], scopes: ["read"], callers: ["view"], inputs: ["page"],
              requiresResource: false, uses: [.display]),
        .init(profile: "ga4", operation: "report", action: "read", origin: origin, endpoint: .official(origin),
              methods: ["oauth"], scopes: ["read"], callers: ["view", "widget"],
              inputs: ["resource", "days", "endDate", "traffic", "page"], uses: [.display]),
        .init(profile: "ga4agent", operation: "compare", action: "read", origin: origin, endpoint: .official(origin),
              methods: ["oauth"], scopes: ["read"], callers: ["agent"],
              inputs: ["resource", "days", "endDate", "traffic"], uses: [.display, .localModel])
    ]

    let resource: String?
    let days: Int
    let endDate: String?
    let page: Int
    let caller: String
    let organic: Bool
    static let pageSize = 50

    init(operation: String, profile: String, caller: String, local: Bool?, input: CJ, selector: String?,
         settings: CJ, subject: String, scopes: Set<String>) throws {
        guard let route = Self.routes.first(where: { $0.operation == operation && $0.profile == profile }),
              route.callers.contains(caller), caller != "agent" || local == true,
              subject != "oauth", subject.wholeMatch(of: /[A-Za-z0-9_-]{1,255}/) != nil,
              scopes == route.scopes, let fields = input.objectValue, route.inputs.isSuperset(of: fields.keys),
              caller == "view" || input["page"] == nil else { throw ComponentAdapterError.denied }
        if route.requiresResource {
            guard let selector, input["resource"] == .string(selector),
                  settings["resources"]?.strings.contains(selector) == true,
                  selector.wholeMatch(of: #/[1-9][0-9]{0,18}/[1-9][0-9]{0,18}/#) != nil
            else { throw ComponentAdapterError.denied }
        } else if selector != nil { throw ComponentAdapterError.denied }

        guard let page = (input["page"] ?? .int(1)).intValue, (1...100).contains(page),
              let days = (input["days"] ?? .int(7)).intValue, [7, 14, 28].contains(days),
              let traffic = (input["traffic"] ?? .string("organic")).stringValue,
              traffic == "organic" || (traffic == "all" && caller == "view")
        else { throw ComponentAdapterError.invalid }
        if let value = input["endDate"] {
            guard let date = value.stringValue else { throw ComponentAdapterError.invalid }
            _ = try GA4Days.parse(date)
        }
        self.resource = selector
        self.caller = caller
        self.page = page
        self.days = days
        self.endDate = input["endDate"]?.stringValue
        organic = traffic == "organic"
    }
}

/// Derive "today" in the property's time zone. Do all civil arithmetic on
/// Gregorian components in UTC, including across spring/fall transitions.
struct GA4Days {
    let start: String
    let middle: String
    let previousEnd: String
    let end: String

    private static var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = .gmt
        return value
    }

    private static func string(_ day: Date) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: day)
        return String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
    }

    static func parse(_ value: String) throws -> Date {
        let fields = value.split(separator: "-").compactMap { Int($0) }
        guard value.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil, fields.count == 3,
              let day = calendar.date(from: DateComponents(year: fields[0], month: fields[1], day: fields[2])),
              string(day) == value else { throw ComponentAdapterError.invalid }
        return day
    }

    /// Relative dates are evaluated by Google when it receives the first
    /// request. Reject a read spanning local midnight instead of labelling
    /// traffic from another day with a stale window.
    static func verifyWindow(_ scope: GA4Scope, result: CJ, finished: Date) throws {
        guard scope.endDate == nil, let end = result["currentEnd"] else { return }
        guard let id = result["timeZone"]?.stringValue, let zone = TimeZone(identifier: id),
              try end == .string(GA4Days(scope, now: finished, zone: zone).end)
        else { throw ComponentAdapterError.conflict }
    }

    init(_ scope: GA4Scope, now: Date, zone: TimeZone) throws {
        var local = Self.calendar
        local.timeZone = zone
        guard let today = Self.calendar.date(from: local.dateComponents([.year, .month, .day], from: now))
        else { throw ComponentAdapterError.invalid }
        let last = try scope.endDate.map(Self.parse) ?? today.addingTimeInterval(-86400)
        guard last < today, today.timeIntervalSince(last) <= 366 * 86400 else { throw ComponentAdapterError.invalid }
        func subtract(_ days: Int) -> String { Self.string(last.addingTimeInterval(-86400 * Double(days))) }
        start = subtract(scope.days * 2 - 1)
        previousEnd = subtract(scope.days)
        middle = subtract(scope.days - 1)
        end = subtract(0)
    }
}
