import AidesCore
@testable import AidesDesktop
import Foundation
import Testing

struct GroupRollupExpiryTests {
    private let now = Date(timeIntervalSince1970: 1000)

    private func source(_ name: String, page: ComponentJSON? = nil, connector: Int? = nil,
                        account: Int? = nil) -> AnalyticsChoice {
        var view: [String:ComponentJSON] = ["id": .string(name + "-page"), "version": .number(2)]
        var service: [String:ComponentJSON] = ["entry": .string(name), "version": .number(5)]
        view["expires"] = page
        service["expires"] = connector.map { .number(Double($0)) }
        return AnalyticsChoice(page: .object(view), connector: .object(service),
                               resource: name + "-resource", label: name, accountExpiry: account)
    }

    private func column(_ source: String) -> ComponentJSON {
        .object(["binding": .string(source + "-page"), "source": .string(source), "status": .string("ok"),
                 "pageVersion": .number(2), "connectorVersion": .number(5), "current": .number(42),
                 "resource": .string(source + "-resource")])
    }

    private func reply(expiry: Int? = 1300, status: String = "ok", denied: Bool = false) -> ComponentJSON {
        let columns: ComponentJSON = .object([
            "ga4": column("ga4"),
            "searchconsole": denied ? .object(["status": .string("denied")]) : column("searchconsole")
        ])
        var fields: [String:ComponentJSON] = ["columns": columns, "status": .string(status)]
        fields["expires"] = expiry.map { .number(Double($0)) }
        return .object(fields)
    }

    @Test func shortPageOverridesOldHostAndLateReplies() throws {
        let selected = [source("ga4", page: .number(1200)), source("searchconsole", page: .number(1010))]
        let display = try #require(AnalyticsComparisonDisplay(reply(), selected: selected, now: now))
        #expect(display.expires == now.addingTimeInterval(10))
        #expect(display.visible(at: now.addingTimeInterval(9.9)) != nil)
        #expect(display.visible(at: now.addingTimeInterval(10)) == nil)
        #expect(AnalyticsComparisonDisplay(reply(), selected: selected, now: now.addingTimeInterval(11)) == nil)
        #expect(AnalyticsComparisonDisplay(reply(expiry: 999), selected: selected, now: now) == nil)
        #expect(AnalyticsComparisonDisplay(reply(expiry: nil), selected: selected, now: now) == nil)
        #expect(AnalyticsComparisonDisplay(reply(status: "unavailable"), selected: selected, now: now) == nil)
    }

    @Test func localSourceBoundsCanOnlyShortenDisplay() throws {
        let selected = [source("ga4", connector: 1007), source("searchconsole", page: .number(1010), account: 1005)]
        let local = try #require(AnalyticsComparisonDisplay(reply(), selected: selected, now: now))
        #expect(local.expires == now.addingTimeInterval(5))
        let remote = try #require(AnalyticsComparisonDisplay(reply(expiry: 1003), selected: selected, now: now))
        #expect(remote.expires == now.addingTimeInterval(3))
        let partial = try #require(AnalyticsComparisonDisplay(reply(status: "partial", denied: true),
                                                             selected: selected, now: now))
        #expect(partial.expires == now.addingTimeInterval(7))
        let unlimited = [source("ga4"), source("searchconsole")]
        let capped = try #require(AnalyticsComparisonDisplay(reply(expiry: 9999), selected: unlimited, now: now))
        #expect(capped.expires == now.addingTimeInterval(300))
    }

    @Test func rejectInvalidGrantAndUnselectedSource() {
        let bad = [source("ga4", page: .string("1010")), source("searchconsole")]
        #expect(AnalyticsComparisonDisplay(reply(), selected: bad, now: now) == nil)
        #expect(AnalyticsComparisonDisplay(reply(), selected: [source("ga4")], now: now) == nil)
        let statusOnly = ComponentJSON.object(["status": .string("unavailable"), "columns": .object([
            "ga4": .object(["status": .string("offline")]), "searchconsole": .object(["status": .string("denied")])
        ])])
        #expect(AnalyticsComparisonDisplay(statusOnly, selected: bad, now: now)?.visible(at: now) == statusOnly)
    }
}
