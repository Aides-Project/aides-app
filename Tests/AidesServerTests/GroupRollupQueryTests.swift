import AidesCore
@testable import AidesServer
import Foundation
import Testing

struct GroupRollupQueryTests {
    let page = UUID(), other = UUID(), workspace = UUID(), installation = UUID(), generation = UUID(), area = UUID()

    private func selection(_ page: UUID, resource: String) -> ComponentJSON {
        .object(["binding": .string(page.uuidString), "version": .number(2), "resource": .string(resource)])
    }

    private func request(_ edits: [String:ComponentJSON] = [:]) -> ComponentJSON {
        let fields: [String:ComponentJSON] = [
            "action": .string("websiteComparison"), "days": .number(7), "endDate": .string("2026-03-02"),
            "presentationVersions": .array([.number(3), .number(4)]),
            "workspaceID": .string(workspace.uuidString), "installation": .string(installation.uuidString),
            "generation": .string(generation.uuidString), "area": .string(area.uuidString),
            "sources": .object(["ga4": selection(page, resource: "10/20"),
                                "searchconsole": selection(other, resource: "sc-domain:example.org")])
        ]
        return .object(fields.merging(edits) { _,new in new })
    }

    @Test func independentInputs() throws {
        let query = try #require(AnalyticsQuery(request()))
        #expect(query.workspace == workspace && query.generation == generation)
        #expect(query.presentations == [3, 4])
        #expect(query.selections[.ga4]?.page == page)
        #expect(query.selections[.searchconsole]?.page == other)
        let ga = query.input(for: .ga4, resource: "10/20")
        let sc = query.input(for: .searchconsole, resource: "sc-domain:example.org")
        #expect(ga["traffic"] == .string("organic") && sc["traffic"] == nil)
        #expect(ga["days"] == sc["days"] && ga["endDate"] == sc["endDate"])
        #expect(ga["resource"] != sc["resource"])
        let one = try #require(AnalyticsQuery(request(["sources": .object(["ga4": selection(page, resource: "10/20")])])))
        #expect(one.selections.count == 1 && one.selections[.searchconsole] == nil)
    }

    @Test func rejectAlteredAuthority() {
        for key in ["agent", "input", "execution", "url", "hostGrant", "project", "workspaceID", "generation",
                    "approval", "operation", "requestID", "caller", "readOnly", "action", "area", "installation", "presentationVersions"] {
            #expect(AnalyticsQuery(request([key: .string("invalid")])) == nil)
        }
        let same = selection(page, resource: "10/20")
        for sources: ComponentJSON in [.object([:]), .object(["ga4agent": same]),
            .object(["ga4": same, "searchconsole": same]),
            .object(["ga4": selection(page, resource: "")]), .object(["ga4": selection(page, resource: "12\n2")]),
            .object(["ga4": .object(["binding": .string(page.uuidString), "resource": .string("10/20"),
                                      "version": .number(2), "operation": .string("compare")])])] {
            #expect(AnalyticsQuery(request(["sources": sources])) == nil)
        }
    }
}

extension GroupRollupQueryTests {
    @Test func revokedSourceHasNoOldValues() throws {
        let query = try #require(AnalyticsQuery(request()))
        var summary = AnalyticsSummary(query: query)
        let row: ComponentJSON = .object([
            "source": .string("ga4"), "resource": .string("10/20"), "unit": .string("sessions"),
            "status": .string("ok"), "traffic": .string("organic"), "partial": .bool(false),
            "fetched": .string("2026-03-14T01:10:03Z"), "timeZone": .string("Asia/Shanghai"),
            "previousStart": .string(query.window.previousStart), "previousEnd": .string(query.window.previousEnd),
            "currentStart": .string(query.window.currentStart), "currentEnd": .string(query.window.currentEnd),
            "previous": .number(10), "current": .number(7), "host": .string("example.org")
        ])
        let snapshot = UUID()
        let ok = summary.accept(row, from: .ga4, connectorVersion: 5, packageVersion: "1.0.0", snapshot: snapshot)
        #expect(ok && summary.coverage == "partial")
        #expect(summary.columns["ga4"]?["snapshot"] == .string(snapshot.uuidString))
        #expect(summary.columns["ga4"]?["connectorVersion"] == .number(5))
        #expect(summary.columns["ga4"]?["pageVersion"] == .number(2))
        #expect(summary.columns["ga4"]?["host"] == nil)
        #expect(summary.columns["searchconsole"] == .object(["status": .string("denied")]))
        let failed = ComponentJSON.object(["status": .string("offline"), "site": .string("sc-domain:example.org"),
                                           "previous": .number(15), "current": .number(9)])
        let accepted = summary.accept(failed, from: .searchconsole, connectorVersion: 9,
                                      packageVersion: "1.0.0", snapshot: UUID())
        #expect(!accepted && summary.coverage == "partial" && summary.domain == "unverified")
        #expect(summary.columns["ga4"]?["current"] == .number(7))
        #expect(summary.columns["searchconsole"] == .object(["status": .string("offline")]))
        let now = Date(timeIntervalSince1970: 1000)
        let settings: [UUID:ComponentJSON] = [page: .object([:]), other: .object(["expires": .number(999)])]
        let expiry = summary.displayExpiry(grant: now.addingTimeInterval(500), settings: settings, now: now)
        #expect(expiry == 1300) // A status-only source is not a participant.
        #expect(summary.displayExpiry(grant: .distantFuture, settings: [:], now: now) == nil)
        #expect(summary.displayExpiry(grant: .distantFuture,
            settings: [page: .object(["expires": .string("bad")])], now: now) == nil)
    }
}

extension GroupRollupQueryTests {
    @Test func pairedTotalsRemainSeparate() throws {
        let query = try #require(AnalyticsQuery(request()))
        for host in ["www.example.org", "other.org"] {
            var summary = AnalyticsSummary(query: query)
            for source in AnalyticsQuery.Source.allCases {
                let resource = try #require(query.selections[source]?.resource)
                let ga = source == .ga4
                var values: [String:ComponentJSON] = [
                    "source": .string(source.rawValue), "resource": .string(resource), "unit": .string(source.unit),
                    "status": .string("ok"), "partial": .bool(false), "fetched": .string("2026-03-12T01:10:03Z"),
                    "timeZone": .string(ga ? "Asia/Tokyo" : "America/Los_Angeles"),
                    "previousStart": .string(query.window.previousStart), "previousEnd": .string(query.window.previousEnd),
                    "currentStart": .string(query.window.currentStart), "currentEnd": .string(query.window.currentEnd),
                    "previous": .number(ga ? 8 : 12), "current": .number(ga ? 10 : 9)
                ]
                if ga {
                    values["traffic"] = .string("organic")
                    values["host"] = .string(host)
                } else {
                    values["site"] = .string(resource)
                    values["dataState"] = .string("final")
                }
                let accepted = summary.accept(.object(values), from: source, connectorVersion: 8,
                                              packageVersion: "1.0.0", snapshot: UUID())
                #expect(accepted)
            }
            #expect(summary.coverage == (host == "www.example.org" ? "ok" : "mismatch"))
            #expect(summary.columns.count == 2)
            #expect(summary.columns["ga4"]?["change"] == .number(0.25))
            #expect(summary.columns["searchconsole"]?["change"] == .number(-0.25))
            #expect(summary.columns["ga4"]?["unit"] == .string("sessions"))
            #expect(summary.columns["searchconsole"]?["unit"] == .string("clicks"))
            let now = Date(timeIntervalSince1970: 1000)
            let settings: [UUID:ComponentJSON] = [
                page: .object(["expires": .number(1100)]), other: .object(["expires": .number(1010)])
            ]
            #expect(summary.displayExpiry(grant: .distantFuture, settings: settings, now: now) == 1010)
            #expect(summary.displayExpiry(grant: now.addingTimeInterval(5), settings: settings, now: now) == 1005)
            #expect(summary.displayExpiry(grant: .distantFuture, settings: settings,
                                          now: now.addingTimeInterval(10)) == nil)
            #expect(summary.displayExpiry(grant: now, settings: settings, now: now) == nil)
        }
    }
}
