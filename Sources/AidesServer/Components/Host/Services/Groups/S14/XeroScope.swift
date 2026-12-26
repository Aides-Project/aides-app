import AidesCore
import Foundation

/// Only the directory can run before the user has selected a tenant.
struct XeroScope: Sendable {
    static let origin = "https://api.xero.com"
    static let routes: [ServiceRoute] = [
        route("organisations", []),
        route("invoices", ["resource", "side", "from", "to", "page"]),
        route("invoice", ["resource", "id"]),
        route("payables", ["resource", "from", "to"]),
        route("week", ["resource"]),
        route("profit", ["resource", "from", "to", "basis", "page"])
    ]

    private static func route(_ operation: String, _ inputs: Set<String>) -> ServiceRoute {
        ServiceRoute(profile: "xero", operation: operation, action: "read", origin: origin, endpoint: .official(origin),
            methods: ["oauth"], scopes: [operation == "profit" ? "reports.read" : "invoices.read"],
            callers: operation == "week" ? ["view", "widget"] : ["view"], inputs: inputs,
            requiresResource: operation != "organisations", uses: [.display])
    }

    let operation: String
    let tenant: String?
    let invoice: String?
    let side: String
    let basis: String
    let page: Int
    let from: String
    let to: String

    static func uuid(_ value: String) -> Bool {
        UUID(uuidString: value)?.uuidString.lowercased() == value && value != "00000000-0000-0000-0000-000000000000"
    }

    init(operation: String, caller: String, input: CJ, selector: String?, settings: CJ,
         subject: String, scopes: Set<String>, now: Date) throws {
        guard let route = Self.routes.first(where: { $0.operation == operation }),
              route.callers.contains(caller), subject.wholeMatch(of: /[a-f0-9]{32}/) != nil,
              scopes.contains("invoices.read"), scopes.isSubset(of: ["invoices.read", "reports.read"]),
              route.scopes.isSubset(of: scopes), let fields = input.objectValue,
              fields.values.allSatisfy({ $0.stringValue != nil }), route.inputs.isSuperset(of: fields.keys)
        else { throw ComponentAdapterError.denied }
        if route.requiresResource {
            guard let selector, Self.uuid(selector), input["resource"] == .string(selector),
                  settings["resources"]?.strings.contains(selector) == true else { throw ComponentAdapterError.denied }
        } else if selector != nil { throw ComponentAdapterError.denied }
        self.operation = operation
        tenant = selector
        invoice = input["id"]?.stringValue
        if operation == "invoice", !Self.uuid(invoice ?? "") { throw ComponentAdapterError.invalid }
        side = input["side"]?.stringValue ?? "payable"
        basis = input["basis"]?.stringValue ?? "accrual"
        let number = input["page"]?.stringValue ?? "1"
        guard let page = Int(number), (1...40).contains(page), String(page) == number,
              ["payable", "receivable"].contains(side), ["accrual", "cash"].contains(basis)
        else { throw ComponentAdapterError.invalid }
        self.page = page
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = .gmt
        guard let interval = calendar.dateInterval(of: operation == "week" ? .weekOfYear : .month, for: now)
        else { throw ComponentAdapterError.invalid }
        from = input["from"]?.stringValue ?? Self.day(interval.start)
        to = input["to"]?.stringValue ?? Self.day(interval.end.addingTimeInterval(-86400))
        let distance = try Self.date(to).timeIntervalSince(Self.date(from))
        guard (0...365 * 86400).contains(distance) else { throw ComponentAdapterError.invalid }
    }

    static func day(_ date: Date) -> String {
        date.ISO8601Format(.iso8601.year().month().day())
    }

    static func date(_ value: String) throws -> Date {
        let style = Date.ISO8601FormatStyle().year().month().day()
        guard value.wholeMatch(of: /[12][0-9]{3}-[0-9]{2}-[0-9]{2}/) != nil,
              let date = try? style.parse(value), day(date) == value else { throw ComponentAdapterError.invalid }
        return date
    }
}
