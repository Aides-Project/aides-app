import AidesCore
import Foundation
import Testing
@testable import AidesServer

private extension SearchConsoleSample {
    static func pageRows(_ indexes: Range<Int>, keyword: String = "苹果", base: String = prefix) -> ServiceResponse {
        let rows = indexes.map { index in
            #"{"keys":["2026-03-08","\#(keyword)","\#(base)\#(index)?private=a#fragment"],"clicks":1,"impressions":5,"ctr":0.2,"position":3.2,"hidden":"sensitive"}"#
        }
        return response(#"{"rows":[\#(rows.joined(separator: ","))],"responseAggregationType":"byPage"}"#)
    }

    static func details(_ page: Int = 1, total count: Int, duplicate: Bool = false) async throws -> CJ {
        let scope = try scope("details", ["keyword": .string("苹果"), "page": .int(page)], site: prefix)
        let api = try api(scope) { read in
            guard case .query(let site, let body) = read else { return response(sites) }
            #expect(site == prefix)
            #expect(body["dataState"] == .string("final") && body["type"] == .string("web"))
            if body["dimensions"] == .array([.string("date")]) {
                #expect(body["dimensionFilterGroups"] == nil)
                return coverage()
            }
            let filter = try #require(body["dimensionFilterGroups"]?.list.first?["filters"]?.list.first)
            #expect(filter == .object(["dimension": .string("query"), "operator": .string("equals"),
                                       "expression": .string("苹果")]))
            if body["dimensions"] == nil {
                #expect(body["aggregationType"] == .string("byProperty"))
                return total(body["endDate"] == .string("2026-03-04") ? 1 : 4)
            }
            #expect(body["aggregationType"] == .string("auto"))
            #expect(body["dimensions"]?.strings == ["date", "query", "page"])
            let offset = try #require(body["startRow"]?.intValue)
            let limit = try #require(body["rowLimit"]?.intValue)
            #expect(limit == 10 || limit == 1)
            #expect(offset == (limit == 10 ? page - 1 : page) * 10)
            if offset >= count { return pageRows(0..<0) }
            if duplicate && limit == 1 { return pageRows(0..<1) }
            return pageRows(offset..<min(offset + limit, count))
        }
        return try await api.execute()
    }
}

struct GroupS15bReplayTests {
    @Test func exactKeywordFilteredTotalsAndIndependentPages() async throws {
        let first = try await SearchConsoleSample.details(total: 11)
        #expect(first["topRowsOnly"] == .bool(true) && first["next"] == .int(2))
        #expect(first["previous"] == .int(1) && first["current"] == .int(4))
        #expect(first["items"]?.list.count == 10)
        let item = try #require(first["items"]?.list.first)
        #expect(item["keyword"] == .string("苹果"))
        #expect(item["landingPage"] == .string(SearchConsoleSample.prefix + "0"))
        #expect(item["hidden"] == nil && item["ctr"] == .number(0.2) && item["position"] == .number(3.2))
        let next = try await SearchConsoleSample.details(2, total: 11)
        #expect(next["items"]?.list.count == 1 && next["next"] == nil)
        #expect(next["items"]?.list.first?["landingPage"] == .string(SearchConsoleSample.prefix + "10"))
        let full = try await SearchConsoleSample.details(total: 10)
        #expect(full["items"]?.list.count == 10 && full["next"] == nil)
        let hidden = try await SearchConsoleSample.details(total: 0)
        #expect(hidden["items"] == .array([]) && hidden["current"] == .int(4))
        await #expect(throws: ComponentAdapterError.conflict) { try await SearchConsoleSample.details(2, total: 10) }
        await #expect(throws: ComponentAdapterError.invalid) {
            try await SearchConsoleSample.details(total: 11, duplicate: true)
        }
    }

    @Test func crossSiteAndUnexpectedDetailsAreRejected() async throws {
        for site in [SearchConsoleSample.prefix, SearchConsoleSample.domain] {
            let scope = try SearchConsoleSample.scope("details", ["keyword": .string("苹果")], site: site)
            let window = try SearchConsoleWindow(scope, now: SearchConsoleWindow.parse("2026-03-14"))
            for base in ["https://example.org.attacker.org/", "https://fakeexample.org/", "http://127.0.0.1/"] {
                let api = try SearchConsoleSample.api(scope) { _ in SearchConsoleSample.pageRows(0..<1, base: base) }
                await #expect(throws: ComponentAdapterError.denied) { try await api.details(site, window) }
            }
            let api = try SearchConsoleSample.api(scope) { _ in SearchConsoleSample.pageRows(0..<1, keyword: "other") }
            await #expect(throws: ComponentAdapterError.invalid) { try await api.details(site, window) }
            let over = try SearchConsoleSample.api(scope) { _ in SearchConsoleSample.pageRows(0..<11) }
            await #expect(throws: ComponentAdapterError.invalid) { try await over.details(site, window) }
        }
    }

    @Test func accessAndTransportFailuresDoNotReplayPriorData() async throws {
        let scope = try SearchConsoleSample.scope(caller: "widget")
        for status in [401, 403, 429, 503, 500] {
            let api = try SearchConsoleSample.api(scope) { read in
                guard case .query(_, let body) = read else { return SearchConsoleSample.response(SearchConsoleSample.sites) }
                if body["endDate"] == .string("2026-03-04") { return SearchConsoleSample.total(2) }
                return SearchConsoleSample.response("private", status: status)
            }
            if [401, 403].contains(status) {
                await #expect(throws: ComponentAdapterError.denied) { try await api.execute() }
            } else {
                let value = try await api.execute()
                #expect(value["status"] == .string(status == 500 ? "unavailable" : "rateLimited"))
                #expect(value["items"] == .array([]) && value["previous"] == nil && value["site"] == nil)
                if status != 500 { #expect(value["retryAfter"] == .int(42)) }
            }
        }
        for failure in [ServiceTransportError.timeout, .connection] {
            let value = try await SearchConsoleSample.api(scope) { _ in throw failure }.execute()
            #expect(value["status"] == .string("offline") && value["current"] == nil)
        }
        let fresh = try await SearchConsoleSample.api(scope) { read in
            guard case .query(_, let body) = read else { return SearchConsoleSample.response(SearchConsoleSample.sites) }
            if body["dimensions"] == nil { return SearchConsoleSample.total(1) }
            #expect(body["dimensions"]?.strings == ["date"])
            return SearchConsoleSample.coverage()
        }.execute()
        #expect(fresh["items"] == .array([]) && fresh["status"] == .string("ok"))
        #expect(fresh["current"] == .int(1) && fresh["source"] == .string("searchconsole"))
    }

    @Test func localAgentGetsOnlySummaryAndRevocationStopsQuery() async throws {
        let scope = try SearchConsoleSample.scope("compare", profile: "searchconsoleagent", caller: "agent", local: true)
        let result = try await SearchConsoleSample.api(scope) { read in
            guard case .query(_, let body) = read else { return SearchConsoleSample.response(SearchConsoleSample.sites) }
            #expect(body["dimensionFilterGroups"] == nil)
            if body["dimensions"] == nil { return SearchConsoleSample.total(2) }
            #expect(body["dimensions"]?.strings == ["date"])
            return SearchConsoleSample.coverage()
        }.execute()
        #expect(result["current"] == .int(2) && result["items"] == .array([]))
        #expect(result["site"] == nil && result["resource"] == nil && result["currentCTR"] == nil)
        let denied = try SearchConsoleSample.api(scope) { read in
            guard case .sites = read else { throw ComponentAdapterError.failed }
            return SearchConsoleSample.response("{}")
        }
        await #expect(throws: ComponentAdapterError.denied) { try await denied.execute() }
    }
}
