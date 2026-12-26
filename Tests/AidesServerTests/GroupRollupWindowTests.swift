import AidesCore
@testable import AidesServer
import Testing

struct GroupRollupWindowTests {
    private let window = AnalyticsWindow(days: 7, end: "2026-03-12")!
    private func response(_ edits: [String:ComponentJSON] = [:]) -> ComponentJSON {
        let row: [String:ComponentJSON] = [
            "source": .string("ga4"), "resource": .string("10/20"), "unit": .string("sessions"),
            "status": .string("ok"), "traffic": .string("organic"), "partial": .bool(false),
            "fetched": .string("2026-03-14T01:10:03.123Z"), "timeZone": .string("Asia/Shanghai"),
            "previousStart": .string("2026-02-27"), "previousEnd": .string("2026-03-05"),
            "currentStart": .string("2026-03-06"), "currentEnd": .string("2026-03-12"),
            "previous": .number(10), "current": .number(7), "delta": .number(90),
            "items": .array([.string("private")]), "email": .string("private")
        ]
        return .object(row.merging(edits) { _, new in new })
    }

    @Test func independentMeasurements() throws {
        let ga = try #require(window.project(response(), source: .ga4, resource: "10/20"))
        #expect(ga["delta"] == .number(-3))
        #expect(ga["change"] == .number(-0.3))
        #expect(ga["items"] == nil && ga["email"] == nil)
        let raw = response(["source": .string("searchconsole"), "unit": .string("clicks"),
                            "site": .string("site"), "dataState": .string("final"),
                            "resource": .string("site"), "timeZone": .string("America/Los_Angeles")])
        let sc = try #require(window.project(raw, source: .searchconsole, resource: "site"))
        #expect(sc["unit"] != ga["unit"] && sc["timeZone"] != ga["timeZone"])
        #expect(sc["previousStart"] == ga["previousStart"] && sc["currentEnd"] == ga["currentEnd"])
        #expect(sc["status"] == .string("ok"))
        for change: [String:ComponentJSON] in [["site": .string("other")], ["dataState": .string("all")],
                                              ["keyword": .string("private")]] {
            let modified = try #require(raw.objectValue).merging(change) { _,new in new }
            #expect(window.project(.object(modified), source: .searchconsole, resource: "site") == nil)
        }
    }

    @Test func rejectWrongDimensions() {
        let changes: [String:ComponentJSON] = [
            "unit": .string("impressions"), "source": .string("searchconsole"), "resource": .string("10/21"),
            "timeZone": .string("invalid"), "traffic": .string("all"), "currentStart": .string("2026-03-05"),
            "current": .number(3.5), "previous": .number(-1), "partial": .null, "status": .string("denied"),
            "fetched": .string("today")
        ]
        for (key, change) in changes {
            #expect(window.project(response([key: change]), source: .ga4, resource: "10/20") == nil)
        }
        #expect(AnalyticsWindow(days: 7, end: "2026-02-29") == nil)
        #expect(AnalyticsWindow(days: 8, end: "2026-03-01") == nil)
        #expect(AnalyticsWindow(days: 14, end: "2024-03-13")?.currentStart == "2024-02-29")
    }

    @Test func suppressInvalidRates() throws {
        for key in ["sampled", "thresholded", "stale", "partial", "truncated", "incomplete", "otherRow"] {
            let row = try #require(window.project(response([key: .bool(true)]), source: .ga4, resource: "10/20"))
            #expect(row["change"] == nil && row["delta"] == nil)
            #expect(row["status"] == .string("partial"))
        }
        let zero = try #require(window.project(response(["previous": .number(0)]), source: .ga4, resource: "10/20"))
        #expect(zero["change"] == nil && zero["zeroBaseline"] == .bool(true))
        #expect(zero["delta"] == .number(7))
        var fields = try #require(response().objectValue)
        fields["previous"] = nil
        let missing = try #require(window.project(.object(fields), source: .ga4, resource: "10/20"))
        #expect(missing["status"] == .string("partial") && missing["previous"] == nil && missing["delta"] == nil)
        fields["current"] = nil
        #expect(window.project(.object(fields), source: .ga4, resource: "10/20")?["status"] == .string("empty"))
    }

    @Test func matchOnlyConfirmedDomain() {
        #expect(AnalyticsWindow.domainStatus(host: nil, site: "sc-domain:example.org") == "unverified")
        #expect(AnalyticsWindow.domainStatus(host: "a.example.org", site: "sc-domain:example.org") == "consistent")
        #expect(AnalyticsWindow.domainStatus(host: "aexample.org", site: "sc-domain:example.org") == "mismatch")
        #expect(AnalyticsWindow.domainStatus(host: "a.example.org", site: "https://a.example.org/blog/") == "unverified")
        #expect(AnalyticsWindow.domainStatus(host: "a.example.org", site: "https://example.org/") == "mismatch")
    }
}
