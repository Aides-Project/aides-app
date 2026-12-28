import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct DocumentReviewTests {
    let owner = AttemptToken(workspaceID: UUID(), taskID: UUID(), attemptID: UUID())
    let model = UUID()
    let first = DocumentReview.Job(id: UUID(), document: UUID(), version: 7)
    let second = DocumentReview.Job(id: UUID(), document: UUID(), version: 3)

    func receipt(_ token: AttemptToken? = nil) -> ModelCallRecord {
        var call = ModelCallRecord(owner: token ?? owner, purpose: .lookup, modelID: model)
        call.dispatchedAt = .now
        call.receivedAt = .now
        return call
    }

    func part(_ job: DocumentReview.Job, _ text: String) -> ContextItem {
        .init(kind: .reference, source: .init(job.document, version: job.version, position: "test"),
              scope: .chat(UUID()), label: "untrusted", text: text, required: true)
    }

    @Test func sharedLineCannotAuthorizeSwappedReceiptsInOneAttempt() throws {
        let line = "Meeting room: Atrium"
        let parts = [part(first, line + "\nMorning"), part(second, "Evening\n" + line)]
        let a = UUID(), b = UUID()
        let calls = [a: receipt(), b: receipt()]
        var review = try DocumentReview(owner: owner, model: model, jobs: [first, second])
        try review.bind(a, to: first)
        try review.bind(b, to: second)
        // One complete, unique match in each source. Neither receipt has
        // been consumed yet, so text matching and deduplication cannot help.
        #expect(throws: ObsoleteAttempt.self) {
            try review.collect(first.id, call: b, note: line, calls: calls, items: parts)
        }
        #expect(throws: ObsoleteAttempt.self) {
            try review.collect(second.id, call: a, note: line, calls: calls, items: parts)
        }
        #expect(try review.collect(second.id, call: b, note: line, calls: calls, items: parts) == .matched)
        #expect(try review.collect(first.id, call: a, note: line, calls: calls, items: parts) == .matched)
    }

    @Test func onlyTheAssignedOriginalCanBindAnUnclaimedDispatch() throws {
        var review = try DocumentReview(owner: owner, model: model, jobs: [first, second])
        let call = UUID()
        let wrong = DocumentReview.Job(id: first.id, document: second.document, version: first.version)
        let stale = DocumentReview.Job(id: first.id, document: first.document, version: first.version + 1)
        #expect(throws: ObsoleteAttempt.self) { try review.bind(call, to: wrong) }
        #expect(throws: ObsoleteAttempt.self) { try review.bind(call, to: stale) }
        #expect(throws: ObsoleteAttempt.self) {
            try review.collect(first.id, call: call, note: "[]", calls: [call: receipt()], items: [])
        }
        try review.bind(call, to: first)
        #expect(throws: ObsoleteAttempt.self) { try review.bind(call, to: second) }
        #expect(throws: ObsoleteAttempt.self) { try review.bind(UUID(), to: first) }
        #expect(throws: ObsoleteAttempt.self) {
            try review.collect(first.id, call: nil, note: nil, calls: [:], items: [])
        }
        #expect(try review.collect(first.id, call: call, note: "[]", calls: [call: receipt()], items: []) == .noMatch)
        #expect(try review.collect(second.id, call: nil, note: nil, calls: [:], items: []) == .invalid)
        #expect(throws: ObsoleteAttempt.self) { try review.bind(UUID(), to: second) }
    }

    @Test func outOfOrderResultsPointAtOriginalLinesOnce() throws {
        let passages = [part(first, "课程\n\n时间：上午\n地址：一楼"), part(second, "时间：下午\n地址：一楼")]
        let citations = [ContextCitation(id: "R5", kind: .reference, location: passages[1].source, label: "A"),
                         ContextCitation(id: "R9", kind: .reference, location: passages[0].source, label: "B")]
        var review = try DocumentReview(owner: owner, model: model, jobs: [first, second])
        let a = UUID(), b = UUID()
        let calls = [a: receipt(), b: receipt()]
        try review.bind(a, to: first)
        try review.bind(b, to: second)
        #expect(try review.collect(second.id, call: b, note: "时间：下午", calls: calls, items: passages) == .matched)
        #expect(throws: ObsoleteAttempt.self) { try review.summary(citations) }
        #expect(throws: ObsoleteAttempt.self) {
            try review.collect(second.id, call: a, note: "地址：一楼", calls: calls, items: passages)
        }
        #expect(throws: ObsoleteAttempt.self) {
            try review.collect(first.id, call: b, note: "地址：一楼", calls: calls, items: passages)
        }
        #expect(try review.collect(first.id, call: a, note: "地址：一楼\n时间：上午", calls: calls, items: passages) == .matched)
        let text = try review.summary(citations)
        #expect(text.contains("R9 line 3") && text.contains("R9 line 4") && text.contains("R5 line 1"))
        #expect(text.contains("different values"))
        #expect(!text.contains("一楼") && !text.contains("下午"))
        #expect(try review.summary(Array(citations.reversed())) == text)
        #expect(throws: ObsoleteAttempt.self) { try review.summary([citations[0]]) }
    }

    @Test(arguments: [false, true])
    func aLocatedLineCanMissTheFieldAvailableInBothSources(_ reverse: Bool) throws {
        let passages = [part(first, "出发地：渔村"), part(second, "出发地：广场\n资料编号：FT12")]
        let citations = [ContextCitation(id: "R2", kind: .reference, location: passages[1].source, label: "B"),
                         ContextCitation(id: "R1", kind: .reference, location: passages[0].source, label: "A")]
        var review = try DocumentReview(owner: owner, model: model, jobs: [first, second])
        let a = UUID(), b = UUID()
        let calls = [a: receipt(), b: receipt()]
        try review.bind(a, to: first)
        try review.bind(b, to: second)
        let rows = [(first.id, a, "出发地：渔村"), (second.id, b, "资料编号：FT12")]
        for (job, call, line) in reverse ? Array(rows.reversed()) : rows {
            #expect(try review.collect(job, call: call, note: line, calls: calls, items: passages) == .matched)
        }
        let hint = try review.summary(citations)
        #expect(hint.contains("R2 line 2") && hint.contains("Unconfirmed comparison for R2"))
        #expect(!hint.contains("Unconfirmed comparison for R1") && !hint.contains("FT12"))
    }

    @Test func multipleRowsWithOneLabelDoNotEraseEarlierDifferences() throws {
        let passages = [part(first, "Rate: 2\nRate: 3"), part(second, "Rate: 3")]
        let citations = [ContextCitation(id: "R1", kind: .reference, location: passages[0].source, label: "A"),
                         ContextCitation(id: "R2", kind: .reference, location: passages[1].source, label: "B")]
        for both in [false, true] {
            var review = try DocumentReview(owner: owner, model: model, jobs: [first, second])
            let a = UUID(), b = UUID()
            let calls = [a: receipt(), b: receipt()]
            try review.bind(a, to: first)
            try review.bind(b, to: second)
            let note = both ? passages[0].text : "Rate: 3"
            #expect(try review.collect(first.id, call: a, note: note, calls: calls, items: passages) == .matched)
            #expect(try review.collect(second.id, call: b, note: "Rate: 3", calls: calls, items: passages) == .matched)
            let summary = try review.summary(citations)
            #expect(summary.contains("different values") == both)
        }
    }

    @Test func priorAttemptOrUnreceivedCallCannotFillASlot() throws {
        let other = AttemptToken(workspaceID: owner.workspaceID, taskID: owner.taskID, attemptID: UUID())
        var missing = receipt()
        missing.receivedAt = nil
        for value in [receipt(other), missing] {
            var review = try DocumentReview(owner: owner, model: model, jobs: [first, second])
            let call = UUID()
            try review.bind(call, to: first)
            #expect(throws: ObsoleteAttempt.self) {
                try review.collect(first.id, call: call, note: "real", calls: [call: value], items: [part(first, "real")])
            }
        }
        #expect(throws: ObsoleteAttempt.self) {
            try DocumentReview(owner: owner, model: model, jobs: [first, first])
        }
    }

    @Test func anOverlappingSliceIsNotAWholeLine() throws {
        let text = String(repeating: "x", count: 1491) + "\nCost: 1000"
        let bytes = Data(text.utf8)
        let doc = LibraryDocument(binding: UUID(), name: "ledger.txt", digest: LocalImport.digest(bytes), version: 1)
        let parts = try Passage.parse(doc, bytes: bytes)
        try #require(parts.count == 2 && parts[0].text.hasSuffix("Cost: 10"))
        let job = DocumentReview.Job(id: first.id, document: doc.id, version: doc.version)
        let items = parts.map { part in
            ContextItem(kind: .reference, source: part.location, scope: .chat(UUID()), label: "ledger",
                        text: part.text, required: true)
        }
        for line in ["Cost: 10", "Cost: 1000", String(repeating: "x", count: 141)] {
            var review = try DocumentReview(owner: owner, model: model, jobs: [job, second])
            let call = UUID()
            try review.bind(call, to: job)
            let accepted = try review.collect(job.id, call: call, note: line, calls: [call: receipt()], items: items)
            #expect(accepted == (line == "Cost: 1000" ? .matched : .invalid))
        }
    }

    @Test func aCompleteLineBesideAChineseSliceBoundaryRemainsAvailable() throws {
        let heading = "票面金额：80"
        let text = String(repeating: "文", count: 599 - heading.count) + "\n" + heading + "\n后记" +
            String(repeating: "文", count: 400)
        let bytes = Data(text.utf8)
        let doc = LibraryDocument(binding: UUID(), name: "原件.txt", digest: LocalImport.digest(bytes), version: 1)
        let parts = try Passage.parse(doc, bytes: bytes)
        try #require(parts.count == 2)
        let items = parts.map { part in
            ContextItem(kind: .reference, source: part.location, scope: .chat(UUID()), label: "original",
                        text: part.text, required: true)
        }
        let cuts = Passage.splitRows(between: items[0], and: items[1])
        #expect(!cuts.end && cuts.start)
    }

    @Test func rejectAmbiguousOrUnsupportedClaimAsAWhole() throws {
        let passages = [part(first, "red\nred\ndo not proceed\nnight\nmoon\nstars"), part(second, "proceed")]
        for note in ["red", "proceed", "night\n[done]", "night\nmoon\nstars", "night\nnight"] {
            var review = try DocumentReview(owner: owner, model: model, jobs: [first, second])
            let call = UUID()
            try review.bind(call, to: first)
            let accepted = try review.collect(first.id, call: call, note: note, calls: [call: receipt()], items: passages)
            #expect(accepted == .invalid)
        }
    }
}
