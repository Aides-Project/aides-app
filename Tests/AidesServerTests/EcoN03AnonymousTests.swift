import Foundation
import Testing
@testable import AidesServer

struct EcoN03AnonymousTests {
    @Test func authorSearchIsOnlyAnonymousOpenAlexGET() throws {
        let endpoint = try ServiceEndpoint(official: "https://api.openalex.org")
        let crossref = try ServiceEndpoint(official: "https://api.crossref.org")
        let plan = ServicePlan(method: "GET", headers: [:], body: nil, mutating: false)
        func check(_ host: ServiceEndpoint, _ path: [String], _ query: String) throws {
            let url = try host.url(segments: path, query: [.init(name: query, value: "Baker")])
            try PublicServiceAPI.check(plan, endpoint: host, url: url, limit: 128 << 10)
        }
        try check(endpoint, ["authors"], "search")
        #expect(throws: ComponentAdapterError.denied) { try check(endpoint, ["authors"], "api_key") }
        #expect(throws: ComponentAdapterError.denied) { try check(endpoint, ["authors", "A123"], "search") }
        #expect(throws: ComponentAdapterError.denied) { try check(crossref, ["authors"], "search") }
    }
}
