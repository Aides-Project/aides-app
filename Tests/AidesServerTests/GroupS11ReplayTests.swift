import AidesCore
import Foundation
import Testing
@testable import AidesServer

private extension StripeSample {
    static func response(_ object: CJ, status: Int = 200, retry: Int? = nil) throws -> ServiceResponse {
        var headers = ["content-type": "application/json; charset=utf-8"]
        if let retry { headers["retry-after"] = String(retry) }
        return ServiceResponse(status: status, headers: headers, body: try JSONEncoder().encode(object))
    }
    static func list(_ path: [String], _ rows: [CJ], more: Bool = false) throws -> ServiceResponse {
        try response(.object(["object": .string("list"), "url": .string("/" + path.joined(separator: "/")),
                              "data": .array(rows), "has_more": .bool(more)]))
    }
    static func run(_ operation: String, _ fields: [String:CJ] = [:], caller: String = "view",
                    accountID: String = account,
                    call: @escaping @Sendable ([String], [String:String]) async throws -> ServiceResponse) async throws -> CJ {
        let plan = try query(operation, fields, caller: caller)
        let api = StripeAPI(query: plan) { path, params in
            let endpoint = try ServiceEndpoint(official: StripeQuery.origin)
            let url = try endpoint.url(segments: path, query: params)
            let request = try ServiceCommand.get.prepare(on: endpoint, path: path, action: "read", headers: [:], profile: "stripe")
            #expect(request.method == "GET" && request.body == nil && !request.mutating)
            #expect(url.host == "api.stripe.com" && url.scheme == "https")
            if path == ["v1", "account"] {
                #expect(params.isEmpty)
                return try response(.object(["object": .string("account"), "id": .string(accountID)]))
            }
            var values = [String:String]()
            for pair in params {
                #expect(values[pair.name] == nil)
                guard let value = pair.value else { throw ComponentAdapterError.invalid }
                values[pair.name] = value
            }
            return try await call(path, values)
        }
        return try await api.execute()
    }
    static func allocation(_ id: String, _ status: String, _ paid: CJ, invoice: String = "in_1") -> CJ {
        row("invoice_payment", id, status, ["invoice": .string(invoice), "amount_paid": paid, "amount_requested": .int(4000),
            "payment": .object(["type": .string("payment_intent"), "payment_intent": .string("pi_" + id.dropFirst(6))])])
    }
}

struct GroupS11ReplayTests {
    private typealias S = StripeSample
    @Test func allocationFollowsInvoicePaymentsAcrossPages() async throws {
        let result = try await S.run("allocations", ["id": .string("in_1")]) { path, params in
            if path == ["v1","invoices","in_1"] {
                #expect(params.isEmpty)
                return try S.response(S.invoice())
            }
            #expect(path == ["v1","invoice_payments"])
            #expect(params["invoice"] == "in_1" && params["limit"] == "20")
            if params["starting_after"] == nil {
                return try S.list(path, [S.allocation("inpay_A", "paid", .int(1300)),
                                         S.allocation("inpay_B", "canceled", .null)], more: true)
            }
            #expect(params["starting_after"] == "inpay_B")
            return try S.list(path, [S.allocation("inpay_C", "paid", .int(700)), S.allocation("inpay_D", "open", .null)])
        }
        #expect(result["allocated"] == .int(2000))
        #expect(result["invoicePaid"] == .int(2000) && result["remaining"] == .int(2000))
        #expect(result["matched"] == .bool(true))
        #expect(result["items"]?.list.compactMap { $0["paid"] } == [.int(1300),.int(700)])
    }

    @Test func forbiddenOrChangedAssociationIsNotAZeroPayment() async throws {
        for status in [200,403] {
            let response = try await S.run("allocations", ["id": .string("in_1")]) { path, _ in
                if path.last == "in_1" { return try S.response(S.invoice()) }
                if status == 403 { return try S.response(.object([:]), status: status) }
                return try S.list(path, [S.allocation("inpay_A", "paid", .int(1000))])
            }
            if status == 403 {
                #expect(response["status"] == .string("forbidden"))
                #expect(response["allocated"] == nil && response["matched"] == nil && response["invoicePaid"] == nil)
            } else {
                #expect(response["matched"] == .bool(false))
            }
        }
        await #expect(throws: ComponentAdapterError.denied) {
            try await S.run("allocations", ["id": .string("in_1")]) { path, _ in
                if path.last == "in_1" { return try S.response(S.invoice()) }
                return try S.list(path, [S.allocation("inpay_A", "paid", .int(1000), invoice: "in_2")])
            }
        }
    }

    @Test func paymentRetryAndRefundAreDistinct() async throws {
        let result = try await S.run("payments", ["currency": .string("jpy"), "state": .string("succeeded")]) { path, params in
            #expect(path == ["v1","payment_intents"])
            #expect(params == ["limit":"20", "created[gte]":"1734393600", "created[lte]":"1736942400"])
            let payment = S.row("payment_intent","pi_1","succeeded",[
                "amount":.int(3000),"amount_received":.int(3000),"client_secret":.string("sensitive")])
            return try S.list(path, [payment])
        }
        #expect(result["items"]?.list.first?["received"] == .int(3000))
        #expect(result["items"]?.list.first?["client_secret"] == nil)
        let charges = try await S.run("charges", ["id": .string("pi_1")]) { path, params in
            #expect(path == ["v1","charges"] && params == ["limit":"20","payment_intent":"pi_1"])
            let rows = ["failed","succeeded"].map { state in
                S.row("charge", "ch_" + state, state, ["payment_intent":.string("pi_1"),"amount":.int(3000),
                    "amount_captured":.int(state == "failed" ? 0 : 3000), "amount_refunded":.int(state == "failed" ? 0 : 200)])
            }
            return try S.list(path, rows)
        }
        #expect(charges["items"]?.list.compactMap { $0["refunded"] } == [.int(0),.int(200)])
        #expect(charges["items"]?.list.compactMap { $0["received"] }.isEmpty == true)
        await #expect(throws: ComponentAdapterError.invalid) {
            try await S.run("charges", ["id": .string("pi_1")]) { path, _ in
                try S.list(path, [S.row("charge","ch_X","succeeded",["payment_intent":.string("pi_2")])])
            }
        }
    }

    @Test func widgetNeverCombinesCurrenciesOrLeaksIdentifiers() async throws {
        let result = try await S.run("overdue", caller: "widget") { path, params in
            #expect(path == ["v1","invoices"] && params["status"] == "open")
            return try S.list(path, [
                S.invoice(), S.invoice("in_2", ["amount_paid":.int(0),"amount_remaining":.int(4000)]),
                S.invoice("in_3", ["currency":.string("usd")]),
                S.invoice("in_4", ["collection_method":.string("charge_automatically"),"due_date":.null]),
                S.invoice("in_5", ["due_date":.int(1_736_999_999)])])
        }
        #expect(result["items"] == .array([
            .object(["currency":.string("JPY"),"count":.int(2),"remaining":.int(6000),"partialCount":.int(1)]),
            .object(["currency":.string("USD"),"count":.int(1),"remaining":.int(2000),"partialCount":.int(1)])]))
        let text = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
        #expect(!text.contains("acct_") && !text.contains("in_") && !text.contains("@") && !text.contains("private"))
    }

    @Test func listPagingRetriesCannotRepeatRows() async throws {
        for page in 1...2 {
            let result = try await S.run("subscriptions", ["page": .string(String(page))]) { path, params in
                #expect(path == ["v1","subscriptions"] && params["status"] == "all")
                let rows = (1...11).map { i in S.row("subscription","sub_" + String(i),"canceled",
                    ["collection_method": .string("charge_automatically"),"cancel_at_period_end":.bool(false)]) }
                return try S.list(path, rows)
            }
            #expect(result["items"]?.list.count == (page == 1 ? 10 : 1))
            #expect(result["next"] == (page == 1 ? .string("2") : nil))
        }
        await #expect(throws: ServiceTransportError.pagination) {
            try await S.run("invoices") { path, _ in try S.list(path, [S.invoice()], more: true) }
        }
        let partial = try await S.run("overdue") { path, params in
            let prior = Int((params["starting_after"] ?? "in_0").dropFirst(3)) ?? 0
            return try S.list(path, [S.invoice("in_" + String(prior + 1))], more: true)
        }
        #expect(partial["status"] == .string("partial") && partial["items"]?.list.first?["count"] == .int(20))
    }

    @Test func malformedResponsesAndWrongAccountsStopTheRead() async throws {
        await #expect(throws: ComponentAdapterError.denied) {
            try await S.run("invoices", accountID: "acct_Other") { _, _ in
                Issue.record("Sent a business query for a different account")
                throw ComponentAdapterError.failed
            }
        }
        for body in [
            #"{"object":"list","url":"/v1/charges","has_more":false,"data":[]}"#,
            #"{"object":"list","url":"/v1/invoices","has_more":false,"has_more":true,"data":[]}"#,
            #"{"object":"list","url":"/v1/invoices","has_more":true,"data":[]}"#,
            #"{"object":"list","url":"/v1/invoices","has_more":false,"data":[],"amount_paid":1.00000000000000001}"#
        ] {
            await #expect(throws: ComponentAdapterError.invalid) {
                try await S.run("invoices") { _, _ in
                    ServiceResponse(status: 200, headers: ["content-type":"application/json"], body: Data(body.utf8))
                }
            }
        }
    }

    @Test func noStalePageAfterRevocationThrottleTimeoutOrOffline() async throws {
        for status in [401, 429, 503, 500, -1, -2, 200] {
            do {
                let result = try await S.run("invoices") { path, params in
                    if status == 200 { return try S.list(path, []) }
                    if params["starting_after"] == nil { return try S.list(path, [S.invoice()], more: true) }
                    if status == -1 { throw ServiceTransportError.connection }
                    if status == -2 { throw ServiceTransportError.timeout }
                    return try S.response(.object([:]), status: status, retry: 47)
                }
                #expect(result["items"] == .array([]))
                if [429,503].contains(status) {
                    #expect(result["status"] == .string("rateLimited") && result["retryAfter"] == .int(47))
                } else if status < 0 {
                    #expect(result["status"] == .string("offline"))
                } else {
                    #expect(result["status"] == .string(status == 200 ? "empty" : "unavailable") && status != 401)
                }
            } catch ComponentAdapterError.denied { #expect(status == 401) }
        }
    }
}
