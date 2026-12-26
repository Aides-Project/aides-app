import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension SearchConsoleSample {
    static func total(_ count: Int?) -> ServiceResponse {
        guard let count else { return response(#"{"responseAggregationType":"byProperty"}"#) }
        return response(#"{"rows":[{"clicks":\#(count),"impressions":10.0,"ctr":\#(Double(count)/10),"position":4.5}],"responseAggregationType":"byProperty"}"#)
    }

    static func coverage(_ count: Int = 14) -> ServiceResponse {
        let days = ["2026-02-26", "2026-02-27", "2026-02-28"] + (1...11).map { String(format: "2026-03-%02d", $0) }
        let rows = days.prefix(count).map { #"{"keys":["\#($0)"],"clicks":0,"impressions":1,"ctr":0,"position":1}"# }
        return response(#"{"rows":[\#(rows.joined(separator: ","))],"responseAggregationType":"byProperty"}"#)
    }

    static func report(_ previous: Int?, _ current: Int?, coverage: Int = 14, agent: Bool = false) async throws -> CJ {
        let scope = agent ? try scope("compare", profile: "searchconsoleagent", caller: "agent", local: true) : try scope()
        let client = try api(scope) { request in
            guard case .query(let site, let body) = request, site == domain else { throw ComponentAdapterError.failed }
            #expect(body["aggregationType"] == .string("byProperty"))
            #expect(body["dataState"] == .string("final"))
            #expect(body["type"] == .string("web"))
            #expect(body["dimensionFilterGroups"] == nil)
            #expect(body["startRow"] == .int(0))
            let plan = try ReportRead.post(body, analytics: false)
            #expect(plan.method == "POST" && !plan.mutating)
            if body["dimensions"] == .array([.string("date")]) {
                #expect(body["startDate"] == .string("2026-02-26") && body["endDate"] == .string("2026-03-11"))
                #expect(body["rowLimit"] == .int(14))
                return Self.coverage(coverage)
            }
            #expect(body["dimensions"] == nil && body["rowLimit"] == .int(1))
            if body["startDate"] == .string("2026-02-26") {
                #expect(body["endDate"] == .string("2026-03-04"))
                return total(previous)
            }
            #expect(body["startDate"] == .string("2026-03-05") && body["endDate"] == .string("2026-03-11"))
            return total(current)
        }
        return try await .object(client.report(domain, SearchConsoleWindow(scope, now: client.now)))
    }
}

struct GroupS15bReportTests {
    @Test func propertyTotalsAndLocalProjection() async throws {
        let value = try await SearchConsoleSample.report(4, 3)
        #expect(value["site"] == .string(SearchConsoleSample.domain) && value["resource"] == value["site"])
        #expect(value["unit"] == .string("clicks") && value["timeZone"] == .string("America/Los_Angeles"))
        #expect(value["dataState"] == .string("final") && value["partial"] == .bool(false))
        #expect(value["currentCTR"] == .number(0.3) && value["previousPosition"] == .number(4.5))
        #expect(value["currentImpressions"] == .int(10) && value["previous"] == .int(4))
        #expect(value["delta"] == .int(-1) && value["changePercent"] == .int(-25))
        let minimal = try await SearchConsoleSample.report(4, 3, agent: true)
        for key in ["site", "resource", "keyword", "currentCTR", "previousImpressions", "currentPosition"] {
            #expect(minimal[key] == nil)
        }
        #expect(minimal["current"] == .int(3) && minimal["changePercent"] == .int(-25))
    }

    @Test func missingIsNotZero() async throws {
        let zero = try await SearchConsoleSample.report(0, 3)
        #expect(zero["previous"] == .int(0) && zero["delta"] == .int(3) && zero["changePercent"] == nil)
        let none = try await SearchConsoleSample.report(nil, nil)
        #expect(none["status"] == .string("empty") && none["previous"] == nil && none["current"] == nil)
        let missing = try await SearchConsoleSample.report(nil, 3)
        #expect(missing["status"] == .string("partial") && missing["previous"] == nil && missing["delta"] == nil)
        let gap = try await SearchConsoleSample.report(2, 3, coverage: 13)
        #expect(gap["partial"] == .bool(true) && gap["delta"] == nil && gap["changePercent"] == nil)
    }

    @Test func invalidMetricsAggregationAndUnfinalizedData() async throws {
        for row in [#"{"clicks":1.5,"impressions":3,"ctr":0.5}"#, #"{"clicks":0,"impressions":3,"ctr":1.1}"#,
                    #"{"clicks":-1,"impressions":3,"ctr":0.5}"#, #"{"impressions":3,"ctr":0.5}"#,
                    #"{"clicks":1,"impressions":3,"ctr":0.5,"position":-2}"#] {
            let value = try JSONDecoder().decode(CJ.self, from: Data(row.utf8))
            #expect(throws: ComponentAdapterError.invalid) { try SearchConsoleMetrics(value) }
        }
        let scope = try SearchConsoleSample.scope()
        let window = try SearchConsoleWindow(scope, now: SearchConsoleWindow.parse("2026-03-14"))
        for body in [#"{"responseAggregationType":"byPage"}"#, #"{"rows":null}"#,
                     #"{"rows":[{"keys":["query"]}],"responseAggregationType":"byProperty"}"#] {
            let api = try SearchConsoleSample.api(scope) { _ in SearchConsoleSample.response(body) }
            await #expect(throws: ComponentAdapterError.invalid) { try await api.report(SearchConsoleSample.domain, window) }
        }
        let api = try SearchConsoleSample.api(scope) { _ in
            SearchConsoleSample.response(#"{"metadata":{"first_incomplete_date":"2026-03-11"}}"#)
        }
        await #expect(throws: ComponentAdapterError.unavailable) { try await api.report(SearchConsoleSample.domain, window) }
    }
}
