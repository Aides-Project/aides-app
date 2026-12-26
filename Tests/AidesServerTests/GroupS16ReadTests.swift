import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension SentrySample {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static func row(_ id: String = "77", kind: String = "regressed") -> String {
        """
        {"id":"\(id)","project":{"id":"34"},"issueCategory":"error","status":"unresolved","substatus":"\(kind)",
         "title":"private","permalink":"https://invalid.example","assignedTo":{"email":"private@example.org"},
         "firstSeen":"2026-10-11T17:35:23.454535Z","lastSeen":"2026-12-03T14:36:52Z","count":"35"}
        """
    }

    static func response(_ body: String, link: String? = nil, status: Int = 200) -> ServiceResponse {
        var headers = ["content-type": "application/json; charset=utf-8"]
        headers["link"] = link
        return ServiceResponse(status: status, headers: headers, body: Data(body.utf8))
    }

    static func link(_ cursor: String = "0:50:0", more: Bool = true) -> String {
        let path = "https://sentry.io/api/0/organizations/12/issues/"
        return """
        <\(path)?&cursor=0:0:1>; rel="previous"; results="false"; cursor="0:0:1", <\(path)?project=34&cursor=\(cursor)>; rel="next"; results="\(more)"; cursor="\(cursor)"
        """
    }
}

struct GroupS16ReadTests {
    typealias F = SentrySample

    @Test func pageAndFilteredRequest() async throws {
        let scope = try F.scope("issues", ["page": "2", "version": "app@1.2.3+4"])
        let api = SentryRead(scope: scope, now: F.now) { path, query in
            let url = try ServiceEndpoint(official: SentryScope.origin).url(segments: path, query: query, trailingSlash: true)
            #expect(url.absoluteString.hasPrefix("https://sentry.io/api/0/organizations/12/issues/?"))
            #expect(url.absoluteString.contains("%2B4"))
            let values = Dictionary(uniqueKeysWithValues: query.map { ($0.name, $0.value ?? "") })
            #expect(values["shortIdLookup"] == "0" && values["environment"] == "production")
            #expect(values["project"] == "34" && values["sort"] == "freq")
            #expect(values["query"] == "is:unresolved issue.category:error first-release:\"app@1.2.3+4\"")
            #expect(values["start"] == F.now.addingTimeInterval(-7 * 86400).ISO8601Format())
            if let cursor = values["cursor"] {
                #expect(cursor == "0:50:0")
                return F.response("[" + F.row() + "]", link: F.link(more: false))
            }
            return F.response("[" + (1...10).map { F.row(String($0)) }.joined(separator: ",") + "]", link: F.link())
        }
        let result = try await api.list()
        let row = try #require(result["items"]?.list.first)
        #expect(result["next"] == nil)
        #expect(row["id"] == .string("77") && row["kind"] == .string("regression"))
        #expect(row["count"] == .int(35))
        #expect(row["link"] == .string("https://sentry.io/organizations/12/issues/77/"))
        #expect(row["title"] == nil && row["assignedTo"] == nil)
    }

    @Test func protectPagination() async throws {
        for link in [F.link().replacingOccurrences(of: "sentry.io", with: "example.org"),
                     F.link().replacingOccurrences(of: "project=34", with: "project=56"),
                     F.link().replacingOccurrences(of: "/12/", with: "/34/"),
                     F.link("not-a-cursor"), F.link() + ", " + F.link()] {
            let api = try SentryRead(scope: F.scope(), now: F.now) { _,_ in F.response("[]", link: link) }
            await #expect(throws: ServiceTransportError.pagination) { try await api.list() }
        }
        for duplicate in [true, false] {
            let api = try SentryRead(scope: F.scope(), now: F.now) { _,query in
                let first = query.allSatisfy { $0.name != "cursor" }
                return F.response("[" + F.row(first || duplicate ? "1" : "2") + "]", link: F.link())
            }
            await #expect(throws: ServiceTransportError.pagination) { try await api.list() }
        }
    }

    @Test func trendCountsDistinctIssuesInAdjacentPeriods() async throws {
        let scope = try F.scope("trend", caller: "widget")
        let api = SentryRead(scope: scope, now: F.now) { _,query in
            let current = query.contains(.init(name: "end", value: F.now.ISO8601Format()))
            return F.response(current ? "[" + F.row("3", kind: "new") + "," + F.row("4", kind: "ongoing") + "]" : "[]")
        }
        let result = try await api.trend()
        #expect(result["items"] == .array([.object(["current": .int(2), "previous": .int(0), "delta": .int(2)])]))
        let incomplete = SentryRead(scope: scope, now: F.now) { _,_ in
            F.response("[" + (1...50).map { F.row(String($0)) }.joined(separator: ",") + "]")
        }
        let partial = try await incomplete.trend()
        #expect(partial["status"] == .string("partial") && partial["items"] == .array([]))
    }

    @Test func rejectWrongProjectEnvironmentOrInvalidPayload() async throws {
        for row in [F.row().replacingOccurrences(of: "\"34\"", with: "\"99\""),
                    F.row().replacingOccurrences(of: "\"error\"", with: "\"performance\""),
                    F.row().replacingOccurrences(of: "\"status\"", with: "\"matchingEventEnvironment\":\"dev\",\"status\""),
                    F.row().replacingOccurrences(of: "\"unresolved\"", with: "\"resolved\"")] {
            let api = try SentryRead(scope: F.scope(), now: F.now) { _,_ in F.response("[" + row + "]") }
            await #expect(throws: ComponentAdapterError.denied) { try await api.list() }
        }
        for raw in ["{}", "[] , \"extra\":[]", "[{\"id\":\"1\",\"id\":\"2\"}]", "[null,]"] {
            let api = try SentryRead(scope: F.scope(), now: F.now) { _,_ in F.response(raw) }
            await #expect(throws: ComponentAdapterError.invalid) { try await api.list() }
        }
    }
}
