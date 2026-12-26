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
                 "resource": .string(source + "-resource"), "previous": .number(21),
                 "delta": .number(21), "change": .number(1), "timeZone": .string("America/Los_Angeles"),
                 "unit": .string(source == "ga4" ? "sessions" : "clicks"),
                 "previousStart": .string("2026-03-01"), "previousEnd": .string("2026-03-07"),
                 "currentStart": .string("2026-03-08"), "currentEnd": .string("2026-03-14"),
                 "fetched": .string("2026-03-16T10:00:00Z"), "snapshot": .string(UUID().uuidString),
                 "packageVersion": .string("1.0.0")])
    }

    private func reply(expiry: Int? = 1300, status: String = "ok", denied: Bool = false) -> ComponentJSON {
        let columns: ComponentJSON = .object([
            "ga4": column("ga4"),
            "searchconsole": denied ? .object(["status": .string("denied")]) : column("searchconsole")
        ])
        var fields: [String:ComponentJSON] = ["columns": columns, "status": .string(status)]
        fields["domain"] = .string("unverified")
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

extension GroupRollupExpiryTests {
    private func altered(_ source: String, _ row: ComponentJSON, coverage: String = "partial") -> ComponentJSON {
        var envelope = reply(status: coverage).objectValue!
        var columns = envelope["columns"]!.objectValue!
        columns[source] = row
        envelope["columns"] = .object(columns)
        return .object(envelope)
    }

    @Test(arguments: ["ga4", "searchconsole"])
    func noStaleReadingsAfterStatusChange(_ name: String) throws {
        let selected = [source("ga4"), source("searchconsole")]
        let original = try #require(column(name).objectValue)
        for status in ["denied", "offline", "rateLimited", "unavailable", "invalid", "empty", "partial", "other"] {
            var row = original
            row["status"] = .string(status)
            let changed = altered(name, .object(row))
            #expect(AnalyticsComparisonDisplay(changed, selected: selected, now: now) == nil, "stale \(status)")
        }
        for key in original.keys {
            var row = original
            row[key] = nil
            let changed = altered(name, .object(row), coverage: "ok")
            #expect(AnalyticsComparisonDisplay(changed, selected: selected, now: now) == nil, "missing \(key)")
        }
        for status in ["offline", "denied", "invalid", "other", "single", "partial"] {
            #expect(AnalyticsComparisonDisplay(reply(status: status), selected: selected, now: now) == nil)
        }
    }

    @Test(arguments: ["ga4", "searchconsole"])
    func preserveOnlyPermittedMeasurements(_ name: String) throws {
        let selected = [source("ga4"), source("searchconsole")]
        var row = try #require(column(name).objectValue)
        row["status"] = .string("partial")
        row["delta"] = nil
        row["change"] = nil
        row["previous"] = nil
        row["current"] = .number(0)
        let partial = altered(name, .object(row))
        #expect(AnalyticsComparisonDisplay(partial, selected: selected, now: now)?.visible(at: now) == partial)
        row["current"] = nil
        row["status"] = .string("empty")
        let empty = altered(name, .object(row))
        #expect(AnalyticsComparisonDisplay(empty, selected: selected, now: now)?.visible(at: now) == empty)
        for key in ["previous", "current", "delta", "change", "zeroBaseline"] {
            var stale = row
            stale[key] = key == "zeroBaseline" ? .bool(true) : .number(0)
            #expect(AnalyticsComparisonDisplay(altered(name, .object(stale)), selected: selected, now: now) == nil)
        }
        for status in ["denied", "offline", "rateLimited", "unavailable", "invalid"] {
            let failure = altered(name, .object(["status": .string(status)]))
            #expect(AnalyticsComparisonDisplay(failure, selected: selected, now: now)?.visible(at: now) == failure)
        }
    }
}

extension GroupRollupExpiryTests {
    @Test func verifyCoverageAndZeroBaseline() throws {
        let selected = [source("ga4"), source("searchconsole")]
        var row = try #require(column("ga4").objectValue)
        row["previous"] = .number(0)
        row["delta"] = row["current"]
        row["change"] = nil
        row["zeroBaseline"] = .bool(true)
        var envelope = try #require(altered("ga4", .object(row), coverage: "mismatch").objectValue)
        envelope["domain"] = .string("mismatch")
        let pair = ComponentJSON.object(envelope)
        #expect(AnalyticsComparisonDisplay(pair, selected: selected, now: now)?.visible(at: now) == pair)
        for field in envelope.keys {
            var missing = envelope
            missing[field] = nil
            #expect(AnalyticsComparisonDisplay(.object(missing), selected: selected, now: now) == nil)
        }
        envelope["domain"] = .string("unverified")
        envelope["status"] = .string("single")
        envelope["columns"] = .object(["ga4": .object(row)])
        let single = ComponentJSON.object(envelope)
        #expect(AnalyticsComparisonDisplay(single, selected: [selected[0]], now: now)?.visible(at: now) == single)
        row["change"] = .number(1)
        envelope["columns"] = .object(["ga4": .object(row)])
        #expect(AnalyticsComparisonDisplay(.object(envelope), selected: [selected[0]], now: now) == nil)
    }
}
