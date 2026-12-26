import AidesCore
import Foundation
import Testing
@testable import AidesServer

private func response(_ body: String, status: Int = 200) -> ServiceResponse {
    ServiceResponse(status: status, headers: ["retry-after": "6"], body: Data(body.utf8))
}

struct EcoN03OpenAlexTests {
    @Test func resolvesBeforeCitingAndProjectsDates() async throws {
        let api = OpenAlex { path, params in
            #expect(path == "works")
            let query = Dictionary(uniqueKeysWithValues: params.map { ($0.name, $0.value ?? "") })
            if query["filter"] == "doi:10.1234/study" {
                #expect(query == ["filter":"doi:10.1234/study", "select":"id,doi", "per_page":"2"])
                return response(#"{"meta":{"count":1},"results":[{"id":"https://openalex.org/W123","doi":"https://doi.org/10.1234/STUDY"}]}"#)
            }
            #expect(query["filter"] == "from_publication_date:2026-11-26,to_publication_date:2026-12-26,cites:W123")
            #expect(query["sort"] == "publication_date:desc")
            #expect(query["per_page"] == "5")
            #expect(query["api_key"] == nil)
            return response(#"{"meta":{"count":7},"results":[{"id":"https://openalex.org/W456","title":"Synthetic","publication_date":"2026-12-02","created_date":"2026-12-10T00:00:00","is_retracted":true,"authorships":[{"author":{"display_name":"Test"}}],"abstract_inverted_index":{"secret":[1]}}]}"#)
        }
        let result = try await api.run(.object(["mode": .string("cites"), "doi": .string(" DOI:10.1234/Study "),
            "since": .string("2026-11-26"), "until": .string("2026-12-26")]), operation: "works")
        let row = try #require(result["items"]?.list.first)
        #expect(row["retracted"] == .bool(true))
        #expect(row["authors"] == .string("Test"))
        #expect(row["indexed"] == .string("2026-12-10"))
        #expect(row["published"] == .string("2026-12-02"))
        #expect(row["doi"] == nil)
        #expect(row["record"]?.text.contains("secret") == false)
        #expect(result["status"] == .string("partial"))
        #expect(result["coverage"]?.list.first?["cited"] == .string("W123"))
    }

    @Test func mismatchedDoiNeverBecomesCitationAnchor() async throws {
        let api = OpenAlex { _, query in
            #expect(query.contains(.init(name:"filter", value:"doi:10.1234/sample")))
            return response(#"{"meta":{"count":1},"results":[{"id":"https://openalex.org/W123","doi":"10.1234/other"}]}"#)
        }
        let result = try await api.run(.object(["mode":.string("cites"),"doi":.string("10.1234/sample")]), operation:"works")
        #expect(result["status"] == .string("unresolved"))
    }

    @Test func invalidQueriesNeverLeaveHost() async throws {
        let api = OpenAlex { _, _ in Issue.record("Unexpected request"); throw ComponentAdapterError.denied }
        for fields in [["cursor":"abc", "query":"test"], ["author":"A1,is_oa:true"], ["since":"2025-02-29"],
                       ["since":"2026-10-02","until":"2026-01-01"], ["doi":"10.1234/a|b", "mode":"lookup"],
                       ["query":"\u{0}bad"], ["year":"2027", "since":"2026-01-10"], ["mode":"cites"], ["api_key":"abc"]] {
            await #expect(throws: ComponentAdapterError.invalid) {
                try await api.run(.object(fields.mapValues { .string($0) }), operation:"works")
            }
        }
    }

    @Test func cursorReplayAndProviderFailuresStayVisible() async throws {
        let input = CJ.object(["cursor":.string("ab+c/=="), "author":.string("A123"), "year":.string("2026")])
        let api = OpenAlex { _, items in
            #expect(items.contains(.init(name:"cursor", value:"ab+c/==")))
            #expect(items.contains(.init(name:"filter", value:"publication_year:2026,author.id:A123")))
            return response(#"{"meta":{"count":8,"next_cursor":"ab+c/=="},"results":[{"id":"https://openalex.org/W456"}]}"#)
        }
        await #expect(throws: ServiceTransportError.pagination) { try await api.run(input, operation:"cursor") }
        for status in [401, 403, 429, 502] {
            let failed = OpenAlex { _, _ in response("{}", status:status) }
            if status < 429 {
                await #expect(throws: ComponentAdapterError.denied) { try await failed.run(input, operation:"cursor") }
            } else {
                await #expect(throws: status == 429 ? OpenAlexIssue.quota(6) : .unavailable) {
                    try await failed.run(input, operation:"cursor")
                }
            }
        }
    }

    @Test func sameNameAuthorsRemainDistinctAndIndependent() async throws {
        let api = OpenAlex { path, _ in
            #expect(path == "authors")
            return response(#"{"meta":{"count":2},"results":[{"id":"https://openalex.org/A1","display_name":"Chan"},{"id":"https://openalex.org/A2","display_name":"Chan"}]}"#)
        }
        let output = try await api.run(.object(["query":.string("Chan")]), operation:"authors")
        #expect(output["items"]?.list.compactMap { $0["id"]?.stringValue } == ["A1", "A2"])
        for route in EcoN03.routes {
            #expect((route.operation == "cursor") == (route.methods == ["token"]))
            #expect(route.uses.isDisjoint(with:[.storage,.automation,.index,.vector,.cloudModel]))
            #expect(route.callers.contains("widget") == (route.operation == "latest"))
        }
    }
}

extension EcoN03OpenAlexTests {
    @Test func keyedContinuationDoesNotRewindAfterInterruption() async throws {
        let api = OpenAlex { _, query in
            if query.contains(.init(name:"cursor", value:"*")) {
                return response(#"{"meta":{"count":10,"next_cursor":"abc1=="},"results":[{"id":"https://openalex.org/W1","title":"Synthetic","publication_date":"2026-01-01"}]}"#)
            }
            #expect(query.contains(.init(name:"cursor", value:"abc1==")))
            throw ServiceTransportError.timeout
        }
        let page = try await api.run(.object(["query": .string("graph")]), operation: "cursor", compact: true)
        let cursor = try #require(page["coverage"]?.list.first?["next"])
        #expect(page["status"] == .string("partial"))
        #expect(page["items"]?.list.first?["record"] == nil)
        await #expect(throws: ServiceTransportError.timeout) {
            try await api.run(.object(["query": .string("graph"), "cursor":cursor]), operation:"cursor")
        }
    }

    @Test func omitBrokenLocationsAndMarkPartialUnicodeTitles() async throws {
        let title = String(repeating: "测", count: 300)
        let api = OpenAlex { _, _ in
            response("{\"meta\":{\"count\":1},\"results\":[{\"id\":\"https://openalex.org/W1\",\"title\":\"\(title)\",\"doi\":\"10.5555/../foo\",\"publication_date\":\"2025-12-10\"}]}")
        }
        let output = try await api.run(.object(["query":.string("test")]), operation:"works")
        let row = try #require(output["items"]?.list.first)
        #expect(output["status"] == .string("partial"))
        #expect(row["doi"] == nil)
        #expect(row["title"]?.text.contains("�") == false)
        #expect(row["title"]?.text.hasSuffix("…") == true)
    }
}
