import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN20cServiceTests {
    let input: CJ = .object(["query": .string("A + B & C"), "mode": .string("title")])

    @Test func credentialFreeHumanReadHasAReviewedAddressAndFixedHeaders() async throws {
        let route = try #require(EcoN20c.routes.first)
        #expect(route.profile == "openlibrary" && route.operation == "lookup")
        #expect(route.callers == ["view"] && route.uses == [.display])
        #expect(route.methods.isEmpty && route.scopes.isEmpty && !route.requiresResource)
        let endpoint = try route.publicEndpoint(for: .object([:]))
        let client = OpenLibraryClient(contact: nil) { query, headers in
            #expect(headers == ["User-Agent": "Aides/Books", "Accept": "application/json"])
            let url = try endpoint.url(segments: query.path, query: query.parameters)
            #expect(url.absoluteString.hasPrefix("https://openlibrary.org/search.json?"))
            #expect(url.absoluteString.contains("A%20%2B%20B%20%26%20C"))
            let plan = try ServiceCommand.get.prepare(on: endpoint, path: query.path, action: "read",
                                                      headers: headers, profile: "openlibrary")
            try PublicServiceAPI.check(plan, endpoint: endpoint, url: url, limit: OpenLibraryClient.limit)
            _ = try ServiceTransport.fields(endpoint, url: url, method: "GET", headers: plan.headers, size: nil)
            #expect(throws: ComponentAdapterError.denied) {
                try ServiceCommand.get.prepare(on: endpoint, path: query.path, action: "read", headers: headers, profile: "other")
            }
            return ServiceResponse(status: 200, headers: ["content-type":"application/json; charset=utf-8"],
                                   body: Data(#"{"start":0,"docs":[],"numFound":0}"#.utf8))
        }
        let result = try await client.lookup(input)
        #expect(result["summary"]?.list.first?["status"] == .string("empty"))
        #expect(try OpenLibraryClient.identity("fixture+books@aides.dev") == "Aides/Books (fixture+books@aides.dev)")
        for raw in ["test@example.org", "user@invalid.test", "mail\nX-Spoof: 1", "https://invalid.example"] {
            #expect(throws: ComponentAdapterError.unavailable) { try OpenLibraryClient.identity(raw) }
        }
    }

    @Test func invalidInputCannotTriggerNetworkAndInvalidResponsesFailClosed() async throws {
        let reject = OpenLibraryClient(contact: nil) { _, _ in
            Issue.record("Invalid ISBN reached the service")
            throw ComponentAdapterError.failed
        }
        await #expect(throws: ComponentAdapterError.invalid) {
            try await reject.lookup(.object(["mode": .string("isbn"), "query": .string("9780306406158")]))
        }
        let html = OpenLibraryClient(contact: nil) { _, _ in
            ServiceResponse(status: 200, headers: ["content-type":"text/html"], body: Data())
        }
        await #expect(throws: ComponentAdapterError.invalid) { try await html.lookup(input) }
        let oversized = OpenLibraryClient(contact: nil) { _, _ in
            ServiceResponse(status: 200, headers: [:], body: Data(count: OpenLibraryClient.limit + 1))
        }
        await #expect(throws: ComponentAdapterError.limit) { try await oversized.lookup(input) }
    }

    @Test func interruptionDenialAndExhaustionNeverProduceBookRows() async throws {
        for code in [401, 403, 404, 408, 429, 500, 503] {
            let client = OpenLibraryClient(contact: nil) { _, _ in
                ServiceResponse(status: code, headers: ["retry-after":"75"], body: Data())
            }
            if code == 401 || code == 403 {
                await #expect(throws: ComponentAdapterError.denied) { try await client.lookup(input) }
                continue
            }
            let result = try await client.lookup(input)
            let expected = code == 404 ? "empty" : code == 429 ? "rateLimited" : "unavailable"
            #expect(result["summary"]?.list.first?["status"] == .string(expected))
            #expect(result["items"] == .array([]))
            if [429,503].contains(code) { #expect(result["summary"]?.list.first?["retryAfter"] == .int(75)) }
        }
        for error in [ServiceTransportError.timeout, .connection] {
            let client = OpenLibraryClient(contact: nil) { _, _ in throw error }
            let result = try await client.lookup(input)
            #expect(result["summary"]?.list.first?["status"] == .string("unavailable"))
        }
        let cancelled = OpenLibraryClient(contact: nil) { _, _ in throw CancellationError() }
        await #expect(throws: CancellationError.self) { try await cancelled.lookup(input) }
    }

    @Test func sharedBudgetStopsAnotherLookupDuringRetryAfter() async throws {
        let budget = OpenLibraryBudget()
        let limited = ServiceResponse(status: 429, headers: ["retry-after":"65"], body: Data())
        _ = try await budget.send { limited }
        await #expect(throws: OpenLibraryBudget.Wait.self) {
            try await budget.send {
                Issue.record("Retry-After was ignored")
                return limited
            }
        }
    }
}
