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

extension EcoN04ReadwiseTests {
    @Test func cursorRoundIncludesSameSecondChangesAndNoStoredText() async throws {
        let prior = "2026-01-01T00:00:00Z"
        let input = ["includeDeleted":"true", "updatedAfter":prior]
        let tape = ReadwiseTape([
            .init(["export"], 200, #"{"nextPageCursor":"a+b=","results":[{"user_book_id":7,"is_deleted":false,"highlights":[{"id":12,"is_deleted":false,"text":"private","updated_at":"2026-01-01T00:00:01.01Z"}]}]}"#, query: input),
            .init(["export"], 200, #"{"nextPageCursor":null,"results":[{"user_book_id":7,"is_deleted":false,"highlights":[{"id":13,"is_deleted":true},{"id":12,"is_deleted":false,"updated_at":"2026-01-01T00:00:01.02Z"}]},{"user_book_id":8,"is_deleted":true}]}"#, query: input.merging(["pageCursor":"a+b="]) { _,new in new })
        ])
        let start = try ReadwiseV2.time("2026-01-01T00:00:06Z")
        let committed: [String:CJ] = ["21": .object(["book": .string("8")])]
        let first = try await tape.api.export(.init(baseline: prior, next: nil), committed: committed, now: start)
        guard case let .page(changes, next?, nil) = first, case let .upsert("12", row) = changes.first
        else { Issue.record("Premature baseline or lost first page"); return }
        #expect(row["text"] == nil)
        let final = try await tape.api.export(.init(baseline: prior, next: next), committed: committed)
        guard case let .page(changes, nil, watermark?) = final, changes.count == 3,
              case .delete("13") = changes[0], case .upsert("12", let updated) = changes[1],
              case .delete("21") = changes[2] else { Issue.record("Missing updates or tombstones"); return }
        #expect(updated["version"] == .string("2026-01-01T00:00:01.02Z"))
        #expect(watermark == "2026-01-01T00:00:01Z")
        await tape.done()
    }

    @Test func malformedContinuationDoesNotCompleteSync() async throws {
        let tape = ReadwiseTape([.init(["export"], 200, #"{"results":[]}"#, query: ["includeDeleted":"true"])])
        await #expect(throws: ComponentAdapterError.invalid) {
            try await tape.api.export(.init(baseline: nil, next: nil), committed: [:])
        }
        await tape.done()
    }

    @Test func searchNeedsHostPinAndReturnsOnlyReviewedFields() async throws {
        let input: CJ = .object(["query": .string("planets")])
        await #expect(throws: ComponentAdapterError.unavailable) {
            try await ReadwiseSearch.run(input, review: nil) { _,_,_ in Issue.record("Unapproved call"); return .null }
        }
        let pin = ReadwiseSearch(tool: "synthetic_search", digest: String(repeating:"a", count:64))
        let payload = "{\"results\":[\(line)]}"
        let reply = try await ReadwiseSearch.run(input, review: pin) { name,digest,args in
            #expect(name == pin.tool)
            #expect(digest == pin.digest)
            #expect(args == ["query": .string("planets")])
            return .object(["content": .array([.object(["type": .string("text"), "text": .string(payload)])])])
        }
        #expect(reply["items"]?.list.first?["id"] == .string("12"))
        #expect(reply["items"]?.list.first?["secret"] == nil)
        await #expect(throws: ComponentAdapterError.denied) {
            try await ReadwiseSearch.run(input, review: pin) { _,_,_ in throw ComponentAdapterError.denied }
        }
    }
}

extension EcoN04ReadwiseTests {
    @Test func onlyOneMutationPerConnectionCanRunAtOnce() async throws {
        let gate = ReadwiseWriteGate(), generation = UUID()
        let result = try await gate.perform(generation) {
            await #expect(throws: ComponentAdapterError.conflict) {
                try await gate.perform(generation) { Issue.record("Duplicate change"); return .null }
            }
            return try await gate.perform(UUID()) { .bool(true) }
        }
        #expect(result == .bool(true))
        let later = try await gate.perform(generation) { .string("released") }
        #expect(later == .string("released"))
    }

    @Test func bookMetadataOmitsDocumentNotesAndPreservesSource() async throws {
        let page = #"{"next":null,"results":[{"id":7,"title":"Title","author":"A","document_note":"private","source":"demo","updated":"2026-01-02T03:04:05Z"}]}"#
        let tape = ReadwiseTape([.init(["books"], 200, page, query:["page_size":"8","page":"1","source":"demo"])])
        let result = try await tape.api.list(.object(["source": .string("demo")]), books: true)
        let book = try #require(result["items"]?.list.first)
        #expect(book["url"] == .string("https://readwise.io/bookreview/7"))
        #expect(book["source"] == .string("demo"))
        #expect(book["document_note"] == nil)
        await tape.done()
    }
}
