import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct AnalyticsTileReportTests {
    typealias J = ComponentJSON

    // Spring DST change on March 8. Both reports end March 11, with
    // different cut-offs in the same civil zone.
    static func sample(_ source: String, resource: String) -> J {
        let ga = source == "ga4"
        var data: [String:J] = [
            "source": .string(source), "resource": .string(resource), "items": .array([]),
            "unit": .string(ga ? "sessions" : "clicks"), "timeZone": .string("America/Los_Angeles"),
            "fetched": .string(ga ? "2026-03-13T00:00:00Z" : "2026-03-15T00:00:00Z"),
            "status": .string("ok"), "partial": .bool(false),
            "previousStart": .string("2026-02-26"), "previousEnd": .string("2026-03-04"),
            "currentStart": .string("2026-03-05"), "currentEnd": .string("2026-03-11"),
            "previous": .number(8), "current": .number(6), "delta": .number(-2), "changePercent": .number(-25)
        ]
        if ga {
            data["traffic"] = .string("organic")
            for key in ["sampled", "thresholded", "otherRow"] { data[key] = .bool(false) }
        } else {
            data["site"] = .string(resource)
            data["dataState"] = .string("final")
        }
        return .object(data)
    }

    @Test(arguments: [14, 28])
    func fallBackAndLongerPeriods(_ days: Int) throws {
        // Both examples end on the Pacific clock-change day. An elapsed
        // time subtraction would pick a different date just before midnight.
        let resource = "sc-domain:example.org"
        let data = Self.sample("searchconsole", resource: resource)
            .updating("fetched", .string("2026-11-05T07:59:59Z"))
            .updating("currentEnd", .string("2026-11-01"))
            .updating("currentStart", .string(days == 14 ? "2026-10-19" : "2026-10-05"))
            .updating("previousEnd", .string(days == 14 ? "2026-10-18" : "2026-10-04"))
            .updating("previousStart", .string(days == 14 ? "2026-10-05" : "2026-09-07"))
        let report = try #require(AnalyticsTileReport(data, source: "searchconsole", resource: resource, days: days))
        #expect(report.current.end == "2026-11-01" && report.delta == -2)
        let later = data.updating("fetched", .string("2026-11-05T08:00:00Z"))
        #expect(AnalyticsTileReport(later, source: "searchconsole", resource: resource, days: days) == nil)
    }

    @Test(arguments: ["ga4", "searchconsole"])
    func onlyValidatedTotals(_ source: String) throws {
        let resource = source == "ga4" ? "123/456" : "https://example.org/News/"
        func report(_ data: J) -> AnalyticsTileReport? {
            AnalyticsTileReport(data, source: source, resource: resource, days: 7)
        }
        let data = Self.sample(source, resource: resource)
        let complete = try #require(report(data))
        #expect(complete.delta == -2 && complete.relativeChange == -0.25)
        let zero = try #require(report(data.updating("previous", .number(0))))
        #expect(zero.delta == 6 && zero.relativeChange == nil)
        let partial = data.updating("partial", .bool(true)).updating("status", .string("partial"))
        #expect(report(partial)?.delta == nil && report(partial)?.relativeChange == nil)
        let missing = try #require(report(partial.updating("current", nil)))
        #expect(missing.previous.count == 8 && missing.current.count == nil && missing.delta == nil)
        let empty = try #require(report(data.updating("previous", nil).updating("current", nil)
            .updating("status", .string("empty"))))
        #expect(empty.previous.count == nil && empty.current.count == nil && !empty.partial)
        for (key, bad) in ["resource": J.string("other"), "source": .string("agent"), "unit": .string("users"),
                           "current": .number(-1), "previous": .number(2.5), "previousStart": .string("2026-02-27"),
                           "currentEnd": .string("2026-03-12"), "fetched": .string("unknown"), "host": .string("private"),
                           "items": .array([.object([:])]), "keyword": .string("private"), "status": .string("offline"),
                           "page": .number(1), "timeZone": .string("invalid"), "partial": .bool(true)] {
            #expect(report(data.updating(key, bad)) == nil)
        }
        #expect(AnalyticsTileReport(data, source: source, resource: resource, days: 14) == nil)
        if source == "ga4" {
            #expect(report(data.updating("traffic", .string("all"))) == nil)
            for flag in ["sampled", "thresholded", "otherRow"] {
                #expect(report(data.updating(flag, .bool(true))) == nil)
                #expect(report(partial.updating(flag, .bool(true)))?.partial == true)
            }
        } else {
            #expect(report(data.updating("site", .string(resource.lowercased()))) == nil)
            #expect(report(data.updating("site", .string(String(resource.dropLast())))) == nil)
            #expect(report(data.updating("dataState", .string("all"))) == nil)
            #expect(report(data.updating("timeZone", .string("America/Vancouver"))) == nil)
        }
    }
}
