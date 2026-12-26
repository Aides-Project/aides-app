import AidesCore
import Foundation

enum GroupS11: ServiceAdapter {
    static let routes = StripeQuery.routes

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let route = session.route, request = session.request
        try route.requirePurposes(request.purposeGrant)
        let account = try session.principal()
        guard route.profile == "stripe", request.profile == route.profile, route.action == "read",
              account.origin == StripeQuery.origin, account.method == "token", !account.expired,
              account.entry == route.profile, account.declaration == route.profile,
              account.endpoint == nil, !account.privateNetwork, request.conditional == nil,
              request.operation["id"] == .string(route.operation) else { throw ComponentAdapterError.denied }
        let query = try StripeQuery(operation: route.operation, caller: request.caller, input: request.input,
                                    selector: request.selector, settings: request.settings, subject: account.subject,
                                    scopes: account.scopes, date: .now)
        let api = StripeAPI(query: query) { path, items in
            try route.requirePurposes(request.purposeGrant)
            try await session.check()
            return try await session.send(.get, path: path, query: items)
        }
        let answer = try await api.execute()
        try await session.check()
        try route.requirePurposes(request.purposeGrant)
        return answer
    }
}

struct StripeAPI: Sendable {
    let query: StripeQuery
    let get: @Sendable ([String], [URLQueryItem]) async throws -> ServiceResponse

    private enum Failure: Error {
        case limited(Int), unavailable, forbidden
    }

    private func send(_ path: [String], _ items: [URLQueryItem] = []) async throws -> (CJ, Int) {
        try Task.checkCancellation()
        let response = try await get(path, items)
        try Task.checkCancellation()
        switch response.status {
        case 200: break
        case 401: throw ComponentAdapterError.denied
        case 403: throw Failure.forbidden
        case 429, 503: throw Failure.limited(min(253_402_300_799, max(5, response.retryAfter ?? 5)))
        case 404, 500...599: throw Failure.unavailable
        default: throw ComponentAdapterError.invalid
        }
        var integers: Set<String> = ["amount_due", "amount_paid", "amount_remaining", "amount_received",
                                     "amount_captured", "amount_refunded", "created", "due_date"]
        // Invoice lines may contain signed credit amounts. They are never
        // projected or used to infer a balance, payment or refund.
        if ["charges", "payment_intents"].contains(path.last ?? "") { integers.insert("amount") }
        guard response.body.count <= 2 << 20, OAuthStandardService.isJSON(response),
              let value = try? ComponentJSONDocument.decode(response.body, path: "stripe", unsignedNumberKeys: integers),
              value["error"] == nil else { throw ComponentAdapterError.invalid }
        return (value, response.body.count)
    }

    func execute() async throws -> CJ {
        var fields: [String:CJ]
        do {
            // Account objects need not carry livemode. H01/H02 enforce a
            // restricted test key and every returned business object must
            // explicitly be a test object, including the invoice header.
            let (account, _) = try await send(["v1", "account"])
            guard account["object"] == .string("account"), account["id"] == .string(query.account),
                  account["deleted"] == nil, (account["livemode"] ?? .bool(false)) == .bool(false)
            else { throw ComponentAdapterError.denied }
            fields = try await report()
        } catch Failure.limited(let seconds) {
            fields = ["status": .string("rateLimited"), "retryAfter": .int(seconds)]
        } catch Failure.forbidden {
            fields = ["status": .string("forbidden")]
        } catch Failure.unavailable {
            fields = ["status": .string("unavailable")]
        } catch let error as ServiceTransportError where [.timeout, .connection].contains(error) {
            fields = ["status": .string("offline")]
        }
        fields["source"] = .string("stripe")
        fields["environment"] = .string("sandbox")
        fields["unit"] = .string("minor")
        fields["fetched"] = try StripeRecord.instant(query.now)
        if let window = query.window {
            fields["from"] = .string(StripeQuery.Window.label(window.start))
            fields["to"] = .string(StripeQuery.Window.label(window.end))
        }
        if fields["items"] == nil { fields["items"] = .array([]) }
        let result = CJ.object(fields)
        guard try JSONEncoder().encode(result).count <= 32_000 else { throw ComponentAdapterError.limit }
        return result
    }

    private func report() async throws -> [String:CJ] {
        let collection: String
        var items = [URLQueryItem(name: "limit", value: "20")]
        var invoice: StripeRecord?
        switch query.operation {
        case "payments": collection = "payment_intents"
        case "invoices", "overdue":
            collection = "invoices"
            items.append(.init(name: "status", value: "open"))
        case "charges":
            collection = "charges"
            items.append(.init(name: "payment_intent", value: query.id))
        case "allocations":
            guard let id = query.id else { throw ComponentAdapterError.denied }
            let (header, _) = try await send(["v1", "invoices", id])
            invoice = try StripeRecord(header, query: query, header: true)
            collection = "invoice_payments"
            items.append(.init(name: "invoice", value: id))
        case "subscriptions":
            collection = "subscriptions"
            // The provider's implicit default excludes canceled subscriptions.
            items.append(.init(name: "status", value: query.state))
        default: throw ComponentAdapterError.denied
        }
        if let window = query.window {
            items.append(.init(name: "created[gte]", value: String(window.start)))
            items.append(.init(name: "created[lte]", value: String(window.end)))
        }
        let path = ["v1", collection]
        let endpoint = try ServiceEndpoint(official: StripeQuery.origin)
        var pages = ServicePagination(initial: try endpoint.url(segments: path, query: items), maxPages: 20)
        var cursor: String?, seen = Set<String>(), records = [StripeRecord]()
        var bytes = 0, partial = false
        let aggregate = invoice != nil || query.operation == "overdue"
        for page in 1...20 {
            var params = items
            if let cursor { params.append(.init(name: "starting_after", value: cursor)) }
            let (value, length) = try await send(path, params)
            bytes += length
            guard value["object"] == .string("list"), value["url"] == .string("/v1/" + collection),
                  case .bool(let more) = value["has_more"], let data = value["data"]?.arrayValue,
                  data.count <= 20, !more || !data.isEmpty else { throw ComponentAdapterError.invalid }
            for object in data {
                let record = try StripeRecord(object, query: query, invoice: invoice)
                guard seen.insert(record.id).inserted else { throw ServiceTransportError.pagination }
                if record.include { records.append(record) }
                cursor = record.id
            }
            guard more else { break }
            if !aggregate && records.count > query.page * 10 { break }
            if page == 20 || bytes > 14 << 20 { partial = true; break }
            guard let cursor else { throw ServiceTransportError.pagination }
            try pages.advance(cursor: cursor)
        }
        var result: [String:CJ] = [:]
        if let invoice {
            let paid = try StripeRecord.money(invoice.fields["paid"])
            result["currency"] = .string(invoice.currency)
            result["invoicePaid"] = .int(paid)
            result["remaining"] = invoice.fields["remaining"]
            if !partial {
                let total = try records.reduce(0) { sum, row in
                    guard let amount = row.fields["paid"] else { return sum }
                    return try StripeRecord.sum(sum, StripeRecord.money(amount))
                }
                result["allocated"] = .int(total)
                result["matched"] = .bool(total == paid)
            }
        }
        let output: [CJ]
        if query.operation == "overdue" {
            // Only a per-currency aggregate may cross the widget boundary.
            let groups = Dictionary(grouping: records, by: \.currency)
            guard groups.count <= 200 else { throw ComponentAdapterError.limit }
            output = try groups.keys.sorted().map { code in
                let rows = groups[code] ?? []
                let balance = try rows.reduce(0) { try StripeRecord.sum($0, StripeRecord.money($1.fields["remaining"])) }
                let part = rows.filter { $0.fields["partialOverdue"] == .bool(true) }.count
                return .object(["currency": .string(code), "count": .int(rows.count),
                                "remaining": .int(balance), "partialCount": .int(part)])
            }
        } else {
            let offset = (query.page - 1) * 10
            output = records.dropFirst(offset).prefix(10).map { .object($0.fields) }
            if records.count > offset + 10 { result["next"] = .string(String(query.page + 1)) }
        }
        result["items"] = .array(output)
        result["status"] = .string(partial ? "partial" : (output.isEmpty ? "empty" : "ok"))
        return result
    }
}
