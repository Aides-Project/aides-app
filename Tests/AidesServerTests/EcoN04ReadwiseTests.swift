import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor ReadwiseTape {
    struct Step: Sendable {
        let method: String
        let path: [String]
        let query: [String:String]
        let body: CJ?
        let response: ServiceResponse

        init(_ path: [String], _ status: Int, _ json: String = "", query: [String:String] = [:],
             method: String = "GET", body: CJ? = nil) {
            self.path = path
            self.method = method
            self.query = query
            self.body = body
            response = ServiceResponse(status: status, headers: ["retry-after": "7"], body: Data(json.utf8))
        }
    }

    private var remaining: [Step]
    init(_ steps: [Step]) { remaining = steps }

    func exchange(_ verb: ServiceCommand, _ path: [String], _ query: [URLQueryItem]) throws -> ServiceResponse {
        guard !remaining.isEmpty else {
            Issue.record("Unexpected request or replay")
            throw ComponentAdapterError.invalid
        }
        let step = remaining.removeFirst()
        #expect(path == step.path)
        #expect(query.count == step.query.count)
        for item in query { #expect(step.query[item.name] == item.value) }
        let request: (String, CJ?) = switch verb {
        case .get: ("GET", nil)
        case .post(let body): ("POST", body)
        case .patch(let body): ("PATCH", body)
        default: ("unexpected", nil)
        }
        #expect(step.method == request.0)
        #expect(step.body == request.1)
        return step.response
    }

    nonisolated var api: ReadwiseV2 { ReadwiseV2 { try await self.exchange($0, $1, $2) } }
    func done() { #expect(remaining.isEmpty) }
}

struct EcoN04ReadwiseTests {
    private let line = #"{"id":12,"book_id":7,"updated":"2026-01-02T03:04:05.001234Z","text":"Sample","note":"Old","location_type":"page","location":9,"tags":[{"name":"Earth"}],"readwise_url":"https://example.invalid","secret":"private"}"#
    private let edit: CJ = .object(["id": .string("12"), "book": .string("7"), "old": .string("Old"),
        "version": .string("2026-01-02T03:04:05.001234Z"), "text": .string("Sample"), "note": .string("New")])

    @Test func verifiesTokenFiltersLocatorsAndNeverFollowsLinks() async throws {
        let tape = ReadwiseTape([.init(["auth"], 204),
            .init(["highlights"], 200, "{\"results\":[\(line)],\"next\":\"https://example.invalid\"}",
                  query: ["page_size":"8", "page":"1", "book_id":"7","highlighted_at__gt":"2026-01-01T00:00:00Z"])])
        try await tape.api.verify()
        let result = try await tape.api.list(.object(["tag": .string("earth"), "book": .string("7"),
            "after": .string("2026-01-01T00:00:00Z")]), books: false)
        #expect(result["next"] == .string("2"))
        #expect(result["status"] == .string("partial"))
        let first = try #require(result["items"]?.list.first)
        #expect(first["url"] == .string("https://readwise.io/open/12"))
        #expect(first["position"] == .string("page 9"))
        #expect(first["secret"] == nil)
        await tape.done()
    }

    @Test func createVerifiesModifiedIDAndBook() async throws {
        let tape = ReadwiseTape([
            .init(["highlights"], 200, #"[{"id":7,"title":"Demo","modified_highlights":[12]}]"#, method: "POST",
                  body: .object(["highlights": .array([.object(["title": .string("Demo"),"text": .string("Sample"),
                    "source_type": .string("aides")])])])),
            .init(["highlights", "12"], 200, line)])
        let result = try await tape.api.create(.object(["title": .string("Demo"), "text": .string("Sample")]))
        #expect(result["status"] == .string("verified"))
        await tape.done()
    }

    @Test func compareBeforePatchAndVerifyAfterwards() async throws {
        let changed = line.replacingOccurrences(of: "Old", with: "New")
        let patch = ReadwiseTape.Step(["highlights","12"], 200, changed, method: "PATCH", body: .object(["note": .string("New")]))
        let tape = ReadwiseTape([.init(["highlights","12"], 200, line), patch, .init(["highlights","12"], 200, changed)])
        let result = try await tape.api.edit(edit)
        #expect(result["status"] == .string("verified"))
        await tape.done()
        let stale = ReadwiseTape([.init(["highlights","12"], 200, changed)])
        await #expect(throws: ComponentAdapterError.conflict) { try await stale.api.edit(edit) }
        await stale.done()
        let lost = ReadwiseTape([.init(["highlights","12"], 200, line), patch, .init(["highlights","12"], 200, line)])
        await #expect(throws: ComponentAdapterError.unknown) { try await lost.api.edit(edit) }
        await lost.done()
    }

    @Test func rotationRechecksLiveDataAndRemovesGoneExcerpts() async throws {
        let review = ReadwiseTape.Step(["review"], 200,
            #"{"review_completed":false,"highlights":[{"id":13,"title":"First"},{"id":12,"title":"Second"}]}"#)
        let tape = ReadwiseTape([review, .init(["highlights","12"], 200, line), review, .init(["highlights","13"], 404)])
        let shown = try await tape.api.review(now: Date(timeIntervalSince1970: 3600))
        #expect(shown["items"]?.list.first?["title"] == .string("Second"))
        #expect(shown["items"]?.list.first?["note"] == nil)
        let gone = try await tape.api.review(now: Date(timeIntervalSince1970: 7200))
        #expect(gone["items"] == .array([]))
        #expect(gone["status"] == .string("stale"))
        await tape.done()
    }

    @Test func denialsAndRateLimitsDoNotRetry() async throws {
        for (status, issue) in [(401, ReadwiseIssue.restricted), (403, .restricted), (402, .subscription),
                                (429, .throttled(7)), (500, .unavailable)] {
            let tape = ReadwiseTape([.init(["auth"], status)])
            await #expect(throws: issue) { try await tape.api.verify() }
            await tape.done()
        }
        let tape = ReadwiseTape([])
        for book in ["../2", "1?query", "9.0", "-4", "0"] {
            await #expect(throws: ComponentAdapterError.invalid) {
                try await tape.api.list(.object(["book": .string(book)]), books: false)
            }
        }
    }
}
