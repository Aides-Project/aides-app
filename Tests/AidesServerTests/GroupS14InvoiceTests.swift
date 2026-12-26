import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension XeroSample {
    static func bill(_ n: Int, due: String = "79.99", currency: String = "EUR", state: String = "AUTHORISED") -> String {
        let id = String(format: "00000000-0000-0000-0000-%012d", n)
        return #"""
        {"InvoiceID":"\#(id)","InvoiceNumber":"B-1","Type":"ACCPAY","Status":"\#(state)",
        "AmountPaid":11.01,"AmountCredited":10,"Total":101,"AmountDue":\#(due),"TotalTax":1.0,
        "DueDateString":"2024-02-29T00:00:00","CurrencyCode":"\#(currency)",
        "Url":"https://untrusted.example","Contact":{"Name":"Sensitive"}}
        """#
    }

    static func bills(_ rows: [String], page: Int = 1, total: Int? = nil, size: Int = 100) -> ServiceResponse {
        let count = total ?? rows.count
        let info = #""page":\#(page),"itemCount":\#(count),"pageCount":\#((count + size - 1) / size),"pageSize":\#(size)"#
        return reply(#"{"Status":"OK","pagination":{\#(info)},"Invoices":[\#(rows.joined(separator: ","))]}"#)
    }

    static func api(_ scope: XeroScope,
                    get: @escaping @Sendable (XeroReader.Request) throws -> ServiceResponse) -> XeroReader {
        XeroReader(scope: scope) { request in
            let target = try ServiceEndpoint(official: "https://api.xero.com")
            let url = try target.url(segments: request.path, query: request.query)
            #expect(url.host == "api.xero.com")
            let plan = try ServiceCommand.get.prepare(on: target, path: request.path, action: "read",
                headers: request.headers, profile: "xero")
            #expect(plan.method == "GET" && !plan.mutating && plan.body == nil)
            if url.path == "/connections" {
                #expect(plan.headers["xero-tenant-id"] == nil)
                return reply("[\(directory)]")
            }
            #expect(plan.headers["xero-tenant-id"] == scope.tenant)
            return try get(request)
        }
    }
}

struct GroupS14InvoiceTests {
    @Test func partialPaymentAndCreditMatchProvider() async throws {
        let api = XeroSample.api(try XeroSample.scope()) { request in
            #expect(request.path == ["api.xro","2.0","Invoices"])
            let query = Dictionary(uniqueKeysWithValues: request.query.map { ($0.name, $0.value ?? "") })
            #expect(query["where"] == #"Type=="ACCPAY" and DueDate>=DateTime(2024,2,1) and DueDate<=DateTime(2024,2,29)"#)
            #expect(query["summaryOnly"] == "true")
            #expect(query["pageSize"] == "25")
            return XeroSample.bills([XeroSample.bill(1), XeroSample.bill(2, due: "0", state: "VOIDED")], size: 25)
        }
        let value = try await api.run(api.invoices)
        let rows = try #require(value["items"]?.arrayValue)
        #expect(rows.count == 2)
        #expect(rows[0]["paid"] == .string("11.01"))
        #expect(rows[0]["credited"] == .string("10"))
        #expect(rows[0]["balance"] == .string("79.99"))
        #expect(rows[0]["tax"] == .string("1"))
        #expect(rows[1]["state"] == .string("VOIDED"))
        #expect(rows[0]["Contact"] == nil && rows[0]["Url"] == nil)
    }

    @Test func originalAndWrongOrganisation() async throws {
        let id = "00000000-0000-0000-0000-000000000001"
        let scope = try XeroSample.scope("invoice", input: ["id": .string(id)])
        let api = XeroSample.api(scope) { request in
            #expect(request.path == ["api.xro", "2.0", "Invoices", id] && request.query.isEmpty)
            return XeroSample.bills([XeroSample.bill(1)])
        }
        let item = try await api.run(api.invoices)
        #expect(item["items"]?.list.first?["id"] == .string(id))
        let changed = XeroSample.api(scope) { _ in XeroSample.bills([XeroSample.bill(2)]) }
        await #expect(throws: ComponentAdapterError.denied) { try await changed.run(changed.invoices) }
        let absent = XeroReader(scope: scope) { request in
            #expect(request.path == ["connections"])
            return XeroSample.reply("[" + XeroSample.directory.replacingOccurrences(of: XeroSample.tenant,
                with: XeroSample.other) + "]")
        }
        let missing = try await absent.run(absent.invoices)
        #expect(missing["status"] == .string("disconnected"))
        #expect(missing["items"] == .array([]))
    }

    @Test func currencyAndPrecisionAndRank() async throws {
        let api = XeroSample.api(try XeroSample.scope("payables")) { request in
            #expect(request.query.contains(.init(name: "Statuses", value: "AUTHORISED")))
            return XeroSample.bills([XeroSample.bill(1, due: "0.1"), XeroSample.bill(2, due: "0.2"),
                XeroSample.bill(3, due: "1234567890123456.01"), XeroSample.bill(4, due: "1234567890123456.02"),
                XeroSample.bill(5, due: "200", currency: "JPY"), XeroSample.bill(6, due: "0")])
        }
        let value = try await api.run(api.invoices)
        let groups = try #require(value["items"]?.arrayValue)
        #expect(groups.count == 2)
        #expect(groups[0]["currency"] == .string("EUR"))
        #expect(groups[0]["balance"] == .string("2469135780246912.33"))
        #expect(groups[0]["count"] == .int(4))
        #expect(groups[0]["top"]?.list.count == 3)
        #expect(groups[0]["top"]?.list.first?["balance"] == .string("1234567890123456.02"))
        #expect(groups[1]["currency"] == .string("JPY") && groups[1]["balance"] == .string("200"))
    }

    @Test func widgetAndPageConflicts() async throws {
        let scope = try XeroSample.scope("week", caller: "widget")
        for duplicate in [true, false] {
            let api = XeroSample.api(scope) { request in
                if request.query.contains(.init(name: "page", value: "1")) {
                    return XeroSample.bills((1...100).map { XeroSample.bill($0) }, total: 101)
                }
                return XeroSample.bills([XeroSample.bill(duplicate ? 1 : 101)], page: 2, total: 101)
            }
            if duplicate {
                await #expect(throws: ComponentAdapterError.conflict) { try await api.run(api.invoices) }
            } else {
                let result = try await api.run(api.invoices)
                #expect(result["items"] == .array([.object(["count": .int(101)])]))
                #expect(result["tenant"] == nil)
            }
        }
        let wrong = XeroSample.api(scope) { _ in XeroSample.bills([XeroSample.bill(1, state: "VOIDED")]) }
        await #expect(throws: ComponentAdapterError.denied) { try await wrong.run(wrong.invoices) }
        let empty = XeroSample.api(scope) { _ in XeroSample.bills([]) }
        let none = try await empty.run(empty.invoices)
        #expect(none["count"] == .int(0))
    }

    @Test func malformedAndOutOfWindow() async throws {
        let row = XeroSample.bill(1)
        for bad in [row.replacingOccurrences(of: "ACCPAY", with: "ACCREC"),
                    row.replacingOccurrences(of: "2024-02-29", with: "2024-03-01"),
                    row.replacingOccurrences(of: "AmountDue", with: "Missing"),
                    row.replacingOccurrences(of: "AmountDue", with: "Total"),
                    XeroSample.bill(1, due: #""0.01bad""#)] {
            let api = XeroSample.api(try XeroSample.scope()) { _ in XeroSample.bills([bad], size: 25) }
            await #expect(throws: ComponentAdapterError.self) { try await api.run(api.invoices) }
        }
    }
}

extension GroupS14InvoiceTests {
    @Test func sameNumberAndObjectInSeparateOrganisations() async throws {
        let second = XeroSample.directory.replacingOccurrences(of: XeroSample.tenant, with: XeroSample.other)
            .replacingOccurrences(of: XeroSample.connection, with: XeroSample.tenant)
        let settings = CJ.object(["resources": .array([.string(XeroSample.tenant), .string(XeroSample.other)])])
        for (tenant, amount) in [(XeroSample.tenant, "10.99"), (XeroSample.other, "2.01")] {
            let scope = try XeroScope(operation: "invoices", caller: "view",
                input: .object(["resource": .string(tenant)]), selector: tenant, settings: settings,
                subject: String(repeating: "a", count: 32), scopes: ["invoices.read"], now: XeroScope.date("2024-02-29"))
            let reader = XeroReader(scope: scope) { request in
                if request.path == ["connections"] { return XeroSample.reply("[\(XeroSample.directory),\(second)]") }
                let own = request.headers["xero-tenant-id"] == XeroSample.tenant
                return XeroSample.bills([XeroSample.bill(1, due: own ? "10.99" : "2.01")], size: 25)
            }
            let value = try await reader.execute()
            #expect(value["tenant"] == .string(tenant))
            #expect(value["items"]?.list.first?["balance"] == .string(amount))
        }
    }

    @Test func receivablesAndLegacyDate() async throws {
        let scope = try XeroSample.scope(input: ["side": .string("receivable")])
        let reader = XeroSample.api(scope) { request in
            #expect(request.query.first?.value?.contains("ACCREC") == true)
            let row = XeroSample.bill(1, due: "0", state: "PAID").replacingOccurrences(of: "ACCPAY", with: "ACCREC")
                .replacingOccurrences(of: #""DueDateString":"2024-02-29T00:00:00""#,
                                      with: #""DueDate":"/Date(1709164800000+0000)/""#)
            return XeroSample.bills([row], size: 25)
        }
        let result = try await reader.execute()
        #expect(result["side"] == .string("receivable"))
        #expect(result["items"]?.list.first?["due"] == .string("2024-02-29"))
    }

    @Test func boundedWidgetDoesNotShowPartialAsZero() async throws {
        let scope = try XeroSample.scope("week", caller: "widget")
        let api = XeroSample.api(scope) { request in
            let page = try #require(Int(request.query.last?.value ?? ""))
            #expect(page <= 10)
            return XeroSample.bills((1...100).map { XeroSample.bill($0 + 100 * page) }, page: page, total: 1001)
        }
        let result = try await api.execute()
        #expect(result["status"] == .string("partial"))
        #expect(result["count"] == nil && result["items"] == .array([]))
    }
}
