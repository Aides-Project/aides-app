import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN03bCrossrefTests {
    let input: CJ = .object(["doi": .string(" HTTPS://doi.org/10.5555/A/b ")])
    let work = #"""
    {"status":"ok","message-type":"work","message":{
      "DOI":"10.5555/A/B","title":["Synthetic\n article"],"container-title":["Synthetic Journal"],
      "author":[{"given":"A","family":"B","affiliation":[{"name":"private"}]},{"name":"Consortium"}],
      "published":{"date-parts":[[2024,2,29]]},"deposited":{"date-time":"2025-01-01T12:00:00Z"},
      "updated-by":[{"type":"retraction","source":"retraction-watch","DOI":"10.5555/notice","updated":{"date-parts":[[2024,12]]}},
                    {"type":"correction","DOI":"10.5555/other"},{"type":"correction","DOI":"10.5555/other"}],
      "update-to":[{"type":"correction","DOI":"10.5555/original"}],
      "abstract":"private","URL":"https://private.invalid/","reference":[{"unstructured":"private"}]
    }}
    """#

    @Test func publicLookupUsesOneReviewedRouteAndExactDOI() async throws {
        let route = try #require(EcoN03b.routes.first)
        #expect(route.callers == ["view", "agent"])
        #expect(route.uses == [.display, .localModel])
        #expect(!route.requiresResource && route.scopes.isEmpty && route.methods.isEmpty)
        let endpoint = try route.publicEndpoint(for: .object([:]))
        let fixture = work
        let client = CrossrefClient(contact: nil) { path, query in
            #expect(query.isEmpty)
            let url = try endpoint.url(segments: path, query: query)
            #expect(url.absoluteString == "https://api.crossref.org/works/10.5555/a/b")
            let plan = try ServiceCommand.get.prepare(on: endpoint, path: path, action: "read",
                                                      headers: ["Accept": "application/json"], profile: "crossref")
            try PublicServiceAPI.check(plan, endpoint: endpoint, url: url, limit: CrossrefClient.limit)
            return ServiceResponse(status: 200, headers: [:], body: Data(fixture.utf8))
        }
        let r = try await client.lookup(input)
        #expect(r["summary"]?.list.first?["status"] == .string("ok"))
        let item = try #require(r["items"]?.list.first)
        #expect(item["doi"] == .string("10.5555/a/b"))
        #expect(item["authors"] == .string("A B, Consortium"))
        #expect(item["published"] == .string("2024-02-29"))
        #expect(item["updated"] == .string("2025-01-01T12:00:00Z"))
        #expect(item["updatedBy"] == .string("retraction · 10.5555/notice · 2024-12 · retraction-watch | correction · 10.5555/other"))
        #expect(item["updates"] == .string("correction · 10.5555/original"))
        #expect(item["retracted"] == .bool(true))
        #expect(item["citation"] == .string("A B, Consortium. Synthetic article. Synthetic Journal. 2024-02-29. https://doi.org/10.5555/a/b"))
        let raw = try #require(item["record"]?.stringValue)
        let record = try ComponentJSONDocument.decode(Data(raw.utf8), path: "record")
        #expect(Set(record.objectValue?.keys.map { $0 } ?? []) == ["title","provider","doi","id","url","journal","authors","published","retracted"])
        #expect(record["provider"] == .string("Crossref"))
        let encoded = try JSONEncoder.sortedComponent(r)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("private"))
    }

    @Test func noticeDoesNotRetractItselfAndMissingTitleIsNotInvented() async throws {
        let client = CrossrefClient(contact: "fixture+research@aides.dev") { _, query in
            #expect(query == [URLQueryItem(name: "mailto", value: "fixture+research@aides.dev")])
            let body = #"{"status":"ok","message-type":"work","message":{"DOI":"10.5555/a/b","published":{"date-parts":[[2023,2,29]]},"issued":{"date-parts":[[2022]]},"update-to":[{"type":"retraction","DOI":"10.5555/example"}]}}"#
            return ServiceResponse(status: 200, headers: [:], body: Data(body.utf8))
        }
        let r = try await client.lookup(input)
        let item = try #require(r["items"]?.list.first)
        #expect(r["summary"]?.list.first?["status"] == .string("partial"))
        #expect(item["published"] == .string("2022"))
        #expect(item["updates"] == .string("retraction · 10.5555/example"))
        #expect(item["retracted"] == nil)
        #expect(item["record"] == nil)
        #expect(item["title"] == nil)
        #expect(item["updated"] == nil)
    }

    @Test func rejectPathSubstitutionExtraParametersAndUnapprovedContact() async throws {
        let reject: @Sendable ([String], [URLQueryItem]) async throws -> ServiceResponse = { _, _ in
            Issue.record("Rejected input reached HTTP")
            throw ComponentAdapterError.failed
        }
        for value in ["https://else.invalid/10.5555/x", "10.5555/../x", "10.5555/./x", "10.5555/x?key=abc",
                      "10.5555/%2f", "10.5555/a//b", "10.5555/a#foo", "10.5555/a\nB", "10.5555/x;method"] {
            #expect(throws: ComponentAdapterError.invalid) { try CrossrefClient.doi(value) }
        }
        await #expect(throws: ComponentAdapterError.invalid) {
            try await CrossrefClient(contact: nil, get: reject).lookup(.object(["doi": .string("10.5555/x"), "key": .string("x")]))
        }
        await #expect(throws: ComponentAdapterError.unavailable) {
            try await CrossrefClient(contact: "invalid@example.invalid", get: reject).lookup(input)
        }
    }

    @Test func malformedOrMisidentifiedMessagesNeverBecomeResults() async throws {
        for bad in ["{}", work.replacingOccurrences(of: "10.5555/A/B", with: "10.5555/other"),
                    work.replacingOccurrences(of: #""status":"ok""#, with: #""status":"failure""#),
                    work.replacingOccurrences(of: #""DOI":"10.5555/A/B""#, with: #""DOI":"10.5555/a/b","DOI":"10.5555/a/b""#)] {
            let client = CrossrefClient(contact: nil) { _, _ in ServiceResponse(status: 200, headers: [:], body: Data(bad.utf8)) }
            await #expect(throws: ComponentAdapterError.invalid) { try await client.lookup(input) }
        }
        let tooLarge = CrossrefClient(contact: nil) { _, _ in
            ServiceResponse(status: 200, headers: [:], body: Data(count: CrossrefClient.limit + 1))
        }
        await #expect(throws: ComponentAdapterError.limit) { try await tooLarge.lookup(input) }
    }

    @Test func distinguishNoMatchExhaustionDenialOfflineAndCancellation() async throws {
        for status in [401, 403, 404, 429, 500, 503] {
            let client = CrossrefClient(contact: nil) { _, _ in
                ServiceResponse(status: status, headers: ["retry-after": "80"], body: Data())
            }
            if [401, 403].contains(status) {
                await #expect(throws: ComponentAdapterError.denied) { try await client.lookup(input) }
            } else {
                let r = try await client.lookup(input)
                let expected = status == 404 ? "empty" : status == 429 ? "rateLimited" : "unavailable"
                #expect(r["items"] == .array([]))
                #expect(r["summary"]?.list.first?["status"] == .string(expected))
                if [429,503].contains(status) { #expect(r["summary"]?.list.first?["retryAfter"] == .int(80)) }
            }
        }
        for error in [ServiceTransportError.timeout, .connection] {
            let client = CrossrefClient(contact: nil) { _, _ in throw error }
            let r = try await client.lookup(input)
            #expect(r["summary"]?.list.first?["status"] == .string("unavailable"))
        }
        let cancelled = CrossrefClient(contact: nil) { _, _ in throw CancellationError() }
        await #expect(throws: CancellationError.self) { try await cancelled.lookup(input) }
    }

    @Test func sharedBackoffRejectsAnImmediateSecondRequest() async throws {
        let gate = CrossrefGate()
        _ = try await gate.perform { ServiceResponse(status: 429, headers: ["retry-after":"45"], body: Data()) }
        await #expect(throws: CrossrefIssue.self) {
            try await gate.perform {
                Issue.record("Repeated HTTP before cooldown")
                throw ComponentAdapterError.failed
            }
        }
    }
}
