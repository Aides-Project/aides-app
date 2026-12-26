import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupS01bQueryTests {
    private func search(_ cursor: String = "", language: String = "zh", keyword: String = "悲惨世界",
                        operation: String = "searchentities", pin: String = "bound",
                        now: Date = .now) throws -> WikidataQuery {
        try WikidataQuery(operation: operation, input: .object(["language":.string(language),
            "query":.string(keyword),"cursor":.string(cursor)]), sources: [pin], now: now)
    }

    @Test func pinnedWireRequestsAndCursorScope() throws {
        let first = try search()
        #expect(!first.parameters.contains { $0.name == "continue" })
        let token = try first.next(.int(17))
        let second = try search(token)
        #expect(second.parameters.contains(URLQueryItem(name: "continue", value: "17")))
        #expect(throws: ServiceTransportError.pagination) { try second.next(.int(17)) }
        #expect(throws: ServiceTransportError.pagination) { try second.next(.int(10)) }
        #expect(throws: ServiceTransportError.pagination) { try second.next(.int(1001)) }
        #expect(throws: ComponentAdapterError.invalid) { try search(token, language: "en") }
        #expect(throws: ComponentAdapterError.invalid) { try search(token, keyword: "Book") }
        #expect(throws: ComponentAdapterError.invalid) { try search(token, operation: "searchentitiesagent") }
        #expect(throws: ComponentAdapterError.invalid) { try search(token, pin: "new") }
        #expect(throws: ComponentAdapterError.invalid) { try search(token, now: .now.addingTimeInterval(901)) }
        #expect(throws: ComponentAdapterError.invalid) { try search("1" + token) }
        let entity = try WikidataQuery(operation: "getentity", input: .object(["language":.string("en"),
            "qid":.string("Q180736")]), sources: ["bound"])
        let endpoint = try ServiceEndpoint(official: "https://www.wikidata.org")
        for request in [first, second, entity] {
            let url = try endpoint.url(segments: WikidataQuery.path, query: request.parameters)
            let plan = ServicePlan(method: "GET", headers: PublicCatalog.headers, body: nil, mutating: false)
            try PublicCatalog.check(plan, endpoint: endpoint, url: url, limit: WikidataQuery.limit)
            #expect(url.path == "/w/api.php")
            #expect(!url.absoluteString.contains("bound"))
        }
    }

    @Test func noCallerSuppliedSelectorsOrExtraParameters() throws {
        for value in ["Q0","Q01","p17","Q1|Q2","Q1#","Q1\n","Q1234567890123","Q1/../"] {
            #expect(throws: ComponentAdapterError.invalid) {
                try WikidataQuery(operation: "getentity", input: .object(["language":.string("zh"),"qid":.string(value)]),
                                  sources: ["bound"])
            }
        }
        for value in ["", " ", "abc\nextra", String(repeating: "中", count: 67)] {
            #expect(throws: ComponentAdapterError.invalid) { try search(keyword: value) }
        }
        #expect(throws: ComponentAdapterError.invalid) { try search(language: "en.example") }
        #expect(throws: ComponentAdapterError.invalid) { try search("17") }
        #expect(throws: ComponentAdapterError.invalid) {
            try WikidataQuery(operation: "searchentities", input: .object(["language":.string("en"),
                "query":.string("Book"),"action":.string("edit")]), sources: ["bound"])
        }
    }
}
