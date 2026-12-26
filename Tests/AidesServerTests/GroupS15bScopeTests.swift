import AidesCore
import Foundation
import Testing
@testable import AidesServer

enum SearchConsoleSample {
    static let domain = "sc-domain:example.org"
    static let prefix = "https://www.example.org/Path/"

    static func scope(_ operation: String = "report", _ fields: [String:CJ] = [:],
                      profile: String = "searchconsole", caller: String = "view", local: Bool? = nil,
                      site: String? = domain, subject: String = "sub123",
                      scopes: Set<String> = ["read"]) throws -> SearchConsoleScope {
        var input = fields
        if let site, input["resource"] == nil { input["resource"] = .string(site) }
        return try SearchConsoleScope(operation: operation, profile: profile, caller: caller, local: local,
            input: .object(input), selector: site, settings: .object(["resources": .array([.string(domain), .string(prefix)])]),
            subject: subject, scopes: scopes)
    }
}

struct GroupS15bScopeTests {
    @Test func onlyRawRegisteredProperties() throws {
        let sample = SearchConsoleSample.self
        _ = try sample.scope("sites", site: nil)
        _ = try sample.scope("report", caller: "widget")
        _ = try sample.scope("compare", profile: "searchconsoleagent", caller: "agent", local: true)
        let selected = try sample.scope("details", site: sample.prefix)
        #expect(selected.site == sample.prefix)
        let url = try ReportRead.target(sample.prefix)
        #expect(url.absoluteString == "https://www.googleapis.com/webmasters/v3/sites/https%3A%2F%2Fwww.example.org%2FPath%2F/searchAnalytics/query")
        #expect(SearchConsoleScope.allowed("http://www.example.org/"))
        for site in ["https://example.org/%2e%2e/", "sc-domain:localhost", "https://user@example.org/",
                     "sc-domain:example.org/path", "https://example.org/?q=foo", "https://example.org/#section"] {
            #expect(!SearchConsoleScope.allowed(site))
        }
        #expect(throws: ComponentAdapterError.denied) { try sample.scope(site: sample.prefix.lowercased()) }
        #expect(throws: ComponentAdapterError.denied) { try sample.scope("report", ["resource": .string(sample.prefix)]) }
        #expect(throws: ComponentAdapterError.denied) { try sample.scope("sites") }
        #expect(throws: ComponentAdapterError.denied) { try sample.scope(site: nil) }
    }

    @Test func isolatedCallersAndFixedQueries() {
        let sample = SearchConsoleSample.self
        #expect(throws: ComponentAdapterError.denied) { try sample.scope(subject: "oauth") }
        #expect(throws: ComponentAdapterError.denied) { try sample.scope(scopes: ["read", "edit"]) }
        #expect(throws: ComponentAdapterError.denied) { try sample.scope(profile: "ga4") }
        #expect(throws: ComponentAdapterError.denied) { try sample.scope("details", caller: "widget") }
        #expect(throws: ComponentAdapterError.denied) { try sample.scope("sites", caller: "agent", site: nil) }
        #expect(throws: ComponentAdapterError.denied) {
            try sample.scope("compare", profile: "searchconsoleagent", caller: "agent", local: false)
        }
        for key in ["keyword", "startRow", "endpoint", "dataState", "dimensions", "aggregationType", "type"] {
            #expect(throws: ComponentAdapterError.denied) { try sample.scope("report", [key: .string("all")]) }
        }
        for entry: [String:CJ] in [["page": .int(101)], ["page": .number(1.5)], ["keyword": .string("a\nb")],
                                   ["keyword": .string("")], ["days": .int(2)], ["endDate": .null]] {
            #expect(throws: ComponentAdapterError.invalid) { try sample.scope("details", entry) }
        }
    }

    @Test func inclusivePacificDays() throws {
        let now = try Date("2026-03-15T06:59:59Z", strategy: .iso8601)
        let window = try SearchConsoleWindow(SearchConsoleSample.scope(), now: now)
        #expect([window.previousStart, window.previousEnd, window.currentStart, window.currentEnd] ==
                ["2026-02-26", "2026-03-04", "2026-03-05", "2026-03-11"])
        let autumn = try SearchConsoleSample.scope("report", ["days": .int(14), "endDate": .string("2025-11-05")])
        let prior = try SearchConsoleWindow(autumn, now: now)
        #expect(prior.previousStart == "2025-10-09")
        #expect(prior.currentStart == "2025-10-23")
        for end in ["2025-03-01", "2026-02-29", "2026-03-14", "2026-03-15", "yesterday", ""] {
            #expect(throws: ComponentAdapterError.invalid) {
                try SearchConsoleWindow(SearchConsoleSample.scope("report", ["endDate": .string(end)]), now: now)
            }
        }
    }
}
