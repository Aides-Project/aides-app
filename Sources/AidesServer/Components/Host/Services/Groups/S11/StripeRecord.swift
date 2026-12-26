import AidesCore
import Foundation

/// The provider's free text, embedded customer fields, addresses, invoice
/// URLs, payment methods and credentials never enter a result or error.
struct StripeRecord {
    let id: String
    let currency: String
    let fields: [String:CJ]
    let include: Bool

    static func money(_ value: CJ?, signed: Bool = false) throws -> Int {
        guard let number = value?.intValue, (signed ? -9_007_199_254_740_991 : 0) <= number,
              number <= 9_007_199_254_740_991 else { throw ComponentAdapterError.invalid }
        return number
    }

    static func sum(_ lhs: Int, _ rhs: Int) throws -> Int {
        // Both arguments have already passed money(). Check the exact JSON
        // integer ceiling before bridging to the host output representation.
        let total = lhs + rhs
        guard (-9_007_199_254_740_991...9_007_199_254_740_991).contains(total) else {
            throw ComponentAdapterError.limit
        }
        return total
    }

    static func instant(_ number: Int) throws -> CJ {
        guard (0...253_402_300_799).contains(number) else { throw ComponentAdapterError.invalid }
        return .string(Date(timeIntervalSince1970: Double(number)).ISO8601Format())
    }

    init(_ row: CJ, query: StripeQuery, invoice: StripeRecord? = nil, header: Bool = false) throws {
        let invalid = ComponentAdapterError.invalid
        let operation = header ? "invoices" : query.operation
        let object: String, prefix: String, states: [String]
        switch operation {
        case "payments": (object, prefix, states) = ("payment_intent", "pi", StripeQuery.paymentStates)
        case "charges": (object, prefix, states) = ("charge", "ch", ["failed", "pending", "succeeded"])
        case "invoices", "overdue": (object, prefix, states) = ("invoice", "in", ["open"])
        case "allocations": (object, prefix, states) = ("invoice_payment", "inpay", ["open", "canceled", "paid"])
        case "subscriptions": (object, prefix, states) = ("subscription", "sub", StripeQuery.subscriptionStates)
        default: throw ComponentAdapterError.denied
        }
        guard row["livemode"] == .bool(false) else { throw ComponentAdapterError.denied }
        guard row["object"] == .string(object), let id = row["id"]?.stringValue,
              StripeQuery.valid(id, prefix: prefix),
              let state = row["status"]?.stringValue, states.contains(state),
              let code = row["currency"]?.stringValue, code.wholeMatch(of: /[a-z]{3}/) != nil,
              let created = row["created"]?.intValue else { throw invalid }
        if let window = query.window, !(window.start...window.end).contains(created) { throw invalid }
        self.id = id
        currency = code.uppercased()
        var visible = query.currency == nil || query.currency == currency
        var result: [String:CJ] = ["id": .string(id), "state": .string(state), "currency": .string(currency),
                                   "created": try Self.instant(created)]
        let root = "https://dashboard.stripe.com/" + query.account + "/test/"
        let path: String
        func collection() throws -> String {
            guard let method = row["collection_method"]?.stringValue,
                  ["send_invoice", "charge_automatically"].contains(method) else { throw invalid }
            return method
        }
        switch operation {
        case "payments":
            path = "payments/" + id
            visible = visible && (query.state == "all" || query.state == state)
            result["amount"] = .int(try Self.money(row["amount"]))
            result["received"] = .int(try Self.money(row["amount_received"]))
        case "charges":
            guard let payment = query.id, row["payment_intent"] == .string(payment) else { throw invalid }
            path = "payments/" + payment
            result["payment"] = .string(payment)
            result["amount"] = .int(try Self.money(row["amount"]))
            result["captured"] = .int(try Self.money(row["amount_captured"]))
            result["refunded"] = .int(try Self.money(row["amount_refunded"]))
        case "invoices", "overdue":
            guard !header || query.id == id else { throw ComponentAdapterError.denied }
            path = "invoices/" + id
            let method = try collection()
            let paid = try Self.money(row["amount_paid"])
            let balance = try Self.money(row["amount_remaining"])
            let automatic = method == "charge_automatically"
            let due = row["due_date"]?.intValue
            if let due { result["due"] = try Self.instant(due) }
            else if !automatic || row["due_date"] != .null { throw invalid }
            let overdue = !automatic && balance > 0 && (due.map { $0 < query.now } ?? false)
            let partial = overdue && paid > 0
            result["amount"] = .int(try Self.money(row["amount_due"]))
            result["paid"] = .int(paid)
            result["remaining"] = .int(balance)
            result["collection"] = .string(method)
            result["overdue"] = .bool(overdue)
            result["partialOverdue"] = .bool(partial)
            if let value = row["total_taxes"], value != .null {
                guard let taxes = value.arrayValue, taxes.count <= 100 else { throw invalid }
                let total = try taxes.reduce(0) { try Self.sum($0, Self.money($1["amount"], signed: true)) }
                result["tax"] = .int(total)
            }
            switch operation == "overdue" ? "overdue" : query.state {
            case "partialOverdue": visible = visible && partial
            case "overdue": visible = visible && overdue
            case "automatic": visible = visible && automatic
            case "pending": visible = visible && !automatic && !overdue
            default: break
            }
        case "allocations":
            guard let invoice, invoice.id == query.id, row["invoice"] == .string(invoice.id),
                  currency == invoice.currency else { throw ComponentAdapterError.denied }
            path = "invoices/" + invoice.id
            let types = ["payment_intent":"pi", "charge":"ch", "payment_record":"pr"]
            guard let payment = row["payment"], let kind = payment["type"]?.stringValue,
                  let tag = types[kind], let reference = payment[kind]?.stringValue,
                  StripeQuery.valid(reference, prefix: tag) else { throw invalid }
            result["invoice"] = .string(invoice.id)
            result["kind"] = .string(kind)
            result["payment"] = .string(reference)
            if state == "paid" {
                result["paid"] = .int(try Self.money(row["amount_paid"]))
            } else if row["amount_paid"] != .null { throw invalid }
        case "subscriptions":
            guard let cancel = row["cancel_at_period_end"], case .bool = cancel else { throw invalid }
            path = "subscriptions/" + id
            visible = visible && (query.state == "all" || query.state == state)
            result["cancelAtPeriodEnd"] = cancel
            result["collection"] = .string(try collection())
        default: throw ComponentAdapterError.denied
        }
        result["link"] = .string(root + path)
        fields = result
        include = visible
    }
}
