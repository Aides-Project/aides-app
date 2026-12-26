import AidesCore
import Foundation

/// A sandbox account is the whole resource. There is no Connected Account,
/// production mode, custom endpoint, URL, provider cursor or model path.
struct StripeQuery: Sendable {
    static let origin = "https://api.stripe.com"
    static let paymentStates = ["requires_payment_method", "requires_confirmation", "requires_action",
                                "processing", "requires_capture", "canceled", "succeeded"]
    static let subscriptionStates = ["incomplete", "incomplete_expired", "trialing", "active",
                                     "past_due", "canceled", "unpaid", "paused"]

    static let routes: [ServiceRoute] = {
        let window: Set<String> = ["resource", "from", "to", "currency"]
        let list = window.union(["state", "page"])
        let detail: Set<String> = ["resource", "id", "page"]
        func read(_ operation: String, _ inputs: Set<String>, _ scopes: Set<String>) -> ServiceRoute {
            ServiceRoute(profile: "stripe", operation: operation, action: "read",
                         origin: origin, endpoint: .official(origin), methods: ["token"], scopes: scopes,
                         callers: operation == "overdue" ? ["view", "widget"] : ["view"],
                         inputs: inputs, uses: [.display])
        }
        return [read("payments", list, ["payments.read"]), read("charges", detail, ["charges.read"]),
                read("invoices", list, ["invoices.read"]), read("overdue", window, ["invoices.read"]),
                read("allocations", detail, ["invoices.read", "allocations.read"]),
                read("subscriptions", list, ["subscriptions.read"])]
    }()

    let account: String
    let operation: String
    let now: Int
    let page: Int
    let id: String?
    let state: String
    let currency: String?
    let window: Window?

    static func valid(_ id: String, prefix: String) -> Bool {
        id.hasPrefix(prefix + "_") && id.dropFirst(prefix.count + 1).wholeMatch(of: /[A-Za-z0-9]{1,128}/) != nil
    }

    init(operation: String, caller: String, input: CJ, selector: String?, settings: CJ,
         subject: String, scopes: Set<String>, date: Date) throws {
        guard let route = Self.routes.first(where: { $0.operation == operation }),
              route.callers.contains(caller), route.scopes.isSubset(of: scopes),
              scopes.isSubset(of: Self.routes.flatMap(\.scopes)),
              Self.valid(subject, prefix: "acct"), selector == subject,
              input["resource"] == .string(subject), settings["resources"] == .array([.string(subject)]),
              let fields = input.objectValue, route.inputs.isSuperset(of: fields.keys),
              fields.values.allSatisfy({ $0.stringValue != nil }) else { throw ComponentAdapterError.denied }
        func text(_ key: String) -> String? {
            guard let value = input[key]?.stringValue, !value.isEmpty else { return nil }
            return value
        }
        let pageText = text("page") ?? "1"
        guard let page = Int(pageText), String(page) == pageText, (1...40).contains(page)
        else { throw ComponentAdapterError.invalid }
        self.page = page
        self.account = subject
        self.operation = operation
        now = Int(date.timeIntervalSince1970)
        if let currency = text("currency") {
            guard currency.wholeMatch(of: /[a-zA-Z]{3}/) != nil else { throw ComponentAdapterError.invalid }
            self.currency = currency.uppercased()
        } else { currency = nil }
        state = text("state") ?? "all"
        let permitted: [String]
        switch operation {
        case "invoices": permitted = ["overdue", "partialOverdue", "automatic", "pending"]
        case "payments": permitted = Self.paymentStates
        case "subscriptions": permitted = Self.subscriptionStates
        default: permitted = []
        }
        guard state == "all" || permitted.contains(state) else { throw ComponentAdapterError.invalid }
        if route.inputs.contains("id") {
            guard let value = text("id"), Self.valid(value, prefix: operation == "charges" ? "pi" : "in")
            else { throw ComponentAdapterError.invalid }
            id = value
            window = nil
        } else {
            id = nil
            window = try Window(from: text("from"), to: text("to"), now: now)
        }
    }

    /// Civil UTC days, inclusive at both ends. Stripe filters creation time,
    /// not when a payment settled or when an outstanding balance came due.
    struct Window: Sendable {
        let start, end: Int
        static func label(_ value: Int) -> String {
            String(Date(timeIntervalSince1970: Double(value)).ISO8601Format().prefix(10))
        }
        static func parse(_ label: String) throws -> Int {
            guard label.wholeMatch(of: /(?:20[0-9]{2})-[0-9]{2}-[0-9]{2}/) != nil,
                  let date = try? Date(label + "T00:00:00Z", strategy: .iso8601),
                  Self.label(Int(date.timeIntervalSince1970)) == label else { throw ComponentAdapterError.invalid }
            return Int(date.timeIntervalSince1970)
        }
        init(from: String?, to: String?, now: Int) throws {
            let today = now / 86400 * 86400
            let last = try to.map(Self.parse) ?? today
            start = try from.map(Self.parse) ?? last - 29 * 86400
            guard last <= today, start <= last, last - start < 366 * 86400 else {
                throw ComponentAdapterError.invalid
            }
            end = min(now, last + 86399)
        }
    }
}
