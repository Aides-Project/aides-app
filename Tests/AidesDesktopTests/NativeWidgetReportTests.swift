import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct NativeWidgetReportTests {
    typealias J = ComponentJSON

    private func check(_ client: ComponentClient, _ workspace: UUID, _ device: UUID, _ view: J, _ widget: J,
                       _ input: J, _ data: J, invalid: J? = nil) async throws {
        await client.refresh(force: true)
        let host = ComponentUpdateHost(workspace: workspace, device: device, address: "test", reset: 0, connection: 1)
        let stamp = try #require(data["fetched"]?.stringValue ?? data["asOf"]?.stringValue)
        let now = try Date(stamp, strategy: .iso8601)
        let limit = now.addingTimeInterval(12)
        let source = ComponentPublication.Source(access: "g", content: "v", calendar: false, shareable: false)
        client.observe(.init(revision: 1, widgetRevision: 1, sources: [widget.fieldID: source]))
        let grant = try #require(NativeWidgetReport.authority(client, host: host, view: view, widget: widget))
        let sample = try #require(NativeWidgetReport(host: host, view: view, grant: grant, input: input, data: data,
                                                     until: limit, now: now))
        #expect(sample.current(client, widget: widget, host: host, now: now))
        #expect(!sample.current(client, widget: widget, host: host, now: limit))
        let peer = ComponentUpdateHost(workspace: workspace, device: UUID(), address: "test", reset: 0, connection: 1)
        #expect(!sample.current(client, widget: widget, host: peer, now: now))
        #expect(!sample.current(client, widget: widget.updating("connectorVersion", .number(5)), host: host, now: now))
        #expect(NativeWidgetReport(host: host, view: view, grant: grant, input: input.updating("resource", .string("foreign")),
                                   data: data, until: limit, now: now) == nil)
        #expect(NativeWidgetReport(host: host, view: view, grant: grant, input: input.updating("other", .string("filter")),
                                   data: data, until: limit, now: now) == nil)
        if let invalid {
            #expect(NativeWidgetReport(host: host, view: view, grant: grant, input: invalid, data: data,
                                       until: limit, now: now) == nil)
        }
        client.observe(.init(revision: 2, widgetRevision: 1, sources: [:]))
        #expect(!sample.current(client, widget: widget, host: host, now: now))
    }

    @Test func weekly() async throws {
        let h = XeroTileFocusTests.Host()
        var form = ComponentActionForm()
        form.fields = .object(["resource": .string(h.tenant), "page": .string("2")])
        let action = J.object(["id": .string("week"), "operation": .string("week"),
                               "input": .object(["resource": .string("$state.resource")])])
        let input = try form.begin(action, row: .null, data: [:])
        form.result = h.response
        let verified = try #require(XeroNativeResult(form))
        try await check(h.client, h.workspace, h.device, h.view, h.widget, input, verified.value)
        #expect(!h.calls.contains("invoke"))
    }

    @Test func overdue() async throws {
        let h = StripeTileFocusTests.Host()
        var form = ComponentActionForm()
        let inputs = try #require(StripeNativeAccess.inputs["overdue"])
        form.fields = .object(["resource": .string(h.resource), "from": .string(""), "to": .string(""),
                               "currency": .string(""), "paymentState": .string("all")])
        let action = J.object(["id": .string("overdue"), "operation": .string("overdue"),
                               "input": .object(inputs.mapValues { .string("$state." + $0) })])
        let input = try form.begin(action, row: .null, data: [:])
        form.result = h.response
        let verified = try #require(StripeNativeResult(form, account: h.resource))
        try await check(h.client, h.workspace, h.device, h.view, h.widget, input, verified.output,
                        invalid: input.updating("currency", .string("USD")))
    }

    @Test(arguments: ["", "v1.2.3"], [1, 2])
    func trend(version: String, page: Int) async throws {
        let h = SentryTileFocusTests.Host()
        let query = SentryNativeQuery(resource: h.resource, days: 7, version: version, page: page)
        let verified = try #require(SentryNativeResult(h.response, operation: "trend", query: query))
        let input = try #require(verified.widgetTrendInput)
        #expect(input == .object(["resource": .string(h.resource), "days": .string("7")]))
        try await check(h.client, h.workspace, h.device, h.view, h.widget, input, h.response,
                        invalid: input.updating("days", .string("14")))
    }

    @Test(arguments: ["ga4","searchconsole"])
    func oneProperty(_ source: String) async throws {
        let h = AnalyticsTileFocusTests.Host(source)
        let input = source == "ga4" ? h.fields.updating("page", .number(1)).updating("traffic", .string("organic")) : h.fields
        let kind = try #require(AnalyticsNativeSource(rawValue: source))
        let request = try #require(AnalyticsNativeRead("report", source: kind,
            fields: kind.defaults.updating("resource", .string(h.resource)), allowed: ["report"], resources: [h.resource]))
        #expect(request.input == input)
        var raw = AnalyticsTileReportTests.sample(source, resource: h.resource)
        if source == "ga4" {
            let row = J.object(["sourceMedium": .string("google / organic"), "date": .string("2026-03-05"),
                                "sessions": .number(1)])
            raw = raw.updating("page", .number(1)).updating("items", .array([row]))
            #expect(AnalyticsTileReport(raw, source: source, resource: h.resource, days: 7) == nil)
            #expect(AnalyticsNativeReceipt(raw.updating("page", nil), request: request) == nil)
        }
        let receipt = try #require(AnalyticsNativeReceipt(raw, request: request))
        let totals = try #require(receipt.widgetTotals)
        #expect(totals["items"] == .array([]) && totals["page"] == nil && totals["current"] == .number(6))
        try await check(h.client, h.workspace, h.device, h.view, h.widget, input, totals,
                        invalid: input.updating("endDate", .string("2026-01-01")))
    }

    @Test func onlyFirstStockPage() async throws {
        let h = ShopTileFocusTests.Host()
        let request = try #require(ShopNativeRead.low(shop: h.shop, location: "10", threshold: "-1"))
        let keys = try #require(ShopNativeAccess.inputs["low"])
        let refs = Dictionary(uniqueKeysWithValues: keys.map { ($0, J.string("$state." + $0)) })
        let prepared = try #require(request.prepare(.object(["id": .string("low"), "operation": .string("low"),
                                                            "input": .object(refs)])))
        var form = ComponentActionForm()
        let input = try form.begin(prepared.action, row: prepared.row, data: [:])
        let data = J.object(["source": .string("Shopify"), "resource": .string(h.shop), "location": .string("10"),
                             "threshold": .number(-1), "warehouse": .string("West"), "page": .number(1),
                             "status": .string("empty"), "checked": .number(5), "unknown": .number(0),
                             "untracked": .number(0), "items": .array([]), "asOf": .string("2026-11-01T23:45:00Z")])
        form.result = data
        let verified = try #require(ShopNativeSelection(form, shop: h.shop))
        #expect(verified.ready && input == verified.read.input)
        try await check(h.client, h.workspace, h.device, h.view, h.widget, input, verified.result,
                        invalid: input.updating("page", .number(2)))
    }
}
