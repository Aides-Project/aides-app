#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Testing

@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct SubscriptionListCoverageTests {
    /// The provider keeps asking for pages, including one beyond the end if
    /// allowed. Only the real host, dataset and fitted reply can stop it.
    @Test(arguments: Flagship.Package.allCases, [false, true])
    func fullListStopsAtTheLastRetainedRow(_ table: Flagship.Package, _ guide: Bool) async throws {
        for question in [Flagship.Question.unrestricted, .perPage, .directPages] {
            let result = try await Flagship.run(table, question, withSkill: guide) { step, purpose, frame in
                if purpose == .reply {
                    #expect(frame.titleReferences == [Array(table.titles.prefix(2)), [table.titles[2]]])
                    return frame.titleReferences.flatMap { $0 }.joined(separator: ", ")
                }
                guard let action = frame.reads.first, frame.reads.count == 1 else { return #"{"action":"answer"}"# }
                return try RealComponentFixture.proposal(action.handle, ["offset":.int((step - 1) * 2), "limit":.int(2)])
            }
            let pages = result.steps.last?.wirePages ?? []
            let stages = result.steps.map(\.purpose)
            let events = result.events
            print("verified-list \(table.rawValue) \(question.rawValue) guide=\(guide) steps=\(stages) receipts=\(result.receipts.map { $0.ids.count }) rawPages=\(pages.map { $0.ids.count }) events=\(events)")
            #expect(stages == ["lookup", "lookup", "reply"])
            #expect(result.calls == 3 && result.received == 3)
            #expect(result.receipts.map(\.ids) == [Array(table.ids.prefix(2)), [table.ids[2]]])
            #expect(pages.isEmpty)
            #expect(result.receipts.count == 2 && result.receipts.allSatisfy { $0.partial && $0.total == 3 })
            #expect(result.titleCounts == [1,1,1])
            #expect(events == ["queued", "started", "gap/insufficientEvidence", "verified", "completed"])
            #expect(result.eventMissing == [0, 0, 1, 0, 0])
            #expect(result.completed && result.pairedAnswer && result.answerMatchesWire && !result.interrupted)
        }
    }

    @Test(arguments: [false, true])
    func retainedPageIsOnlyAGapIfMoreWasRequested(_ all: Bool) async throws {
        let request = Flagship.Single(id: "extent", question: "请显示任务标题，每页读取两条，" +
            (all ? "读到末尾。" : "读完第一页就停。"), skill: "tasks", tables: ["tasks"])
        let result = try await Flagship.run(.tasks, .unrestricted, withSkill: false, single: request) { n, purpose, frame in
            if purpose == .reply {
                return frame.titleReferences.flatMap { $0 }.joined(separator: ", ")
            }
            guard let op = frame.reads.first else { return #"{"action":"answer"}"# }
            return try RealComponentFixture.proposal(op.handle, ["offset":.int(2 * (n-1)), "limit":.int(2)])
        }
        let expected = Array(Flagship.Package.tasks.ids.prefix(all ? 3 : 2))
        #expect(result.receipts.flatMap(\.ids) == expected)
        #expect(result.steps.last?.wirePages.isEmpty == true)
        #expect(result.calls == (all ? 3 : 2))
        #expect(result.titleCounts == (all ? [1,1,1] : [1,1,0]))
        let intermediate = all ? ["gap/insufficientEvidence"] : []
        let events = ["queued","started"] + intermediate + ["verified","completed"]
        #expect(result.events == events)
        #expect(result.eventMissing == (all ? [0,0,1,0,0] : [0,0,0,0]))
        #expect(result.pairedAnswer && result.answerMatchesWire && !result.interrupted)
    }

    @Test(arguments: ["stop", "skip", "overlap"])
    func aGapIsNotACompleteTable(_ mode: String) async throws {
        let result = try await Flagship.run(.notes, .unrestricted, withSkill: false) { step, purpose, frame in
            if purpose == .reply { return "Incomplete list." }
            guard let action = frame.reads.first, step == 1 || step == 2 && mode != "stop" else {
                return #"{"action":"answer"}"#
            }
            let offset = step == 1 ? 0 : (mode == "skip" ? 4 : 1)
            return try RealComponentFixture.proposal(action.handle, ["offset":.int(offset), "limit":.int(2)])
        }
        #expect(result.completed && result.pairedAnswer)
        #expect(result.receipts.first?.ids == ["N17","N42"])
        #expect(result.events.dropFirst(2).first == "gap/insufficientEvidence")
        #expect(result.events.last == "completed/insufficientEvidence")
        #expect((result.eventMissing?.last ?? 0) > 0)
    }
}
#endif

#if DEBUG
struct StoragePageSequenceTests {
    let target = AidesCore.SourceLocation(UUID(), version: 7, position: "collection")
    func page(_ keys: [String], total: Int = 3, offset: Int, limit: Int = 2,
              revision: Int = 9, other: AidesCore.SourceLocation? = nil, extra: [String: CJ] = [:],
              partial: Bool? = nil, truncate: Bool = false) throws -> (VerifiedEvidence.Read,String) {
        let address = other ?? target
        var fields = extra
        fields["limit"] = .int(limit)
        fields["offset"] = .int(offset)
        let proposal = Lookup(op: .read_operation, handle: nil, query: nil, filter: nil, input: .object(fields))
        let fingerprint = try VerifiedEvidence.Read.key(proposal, target: address)
        let value = CJ.object(["items":.array(keys.map { .object(["id":.string($0)]) }),
            "total":.int(total), "revision":.int(revision),
            "partial":.bool(partial ?? (offset > 0 || keys.count < total))])
        let bytes = try JSONEncoder.sortedComponent(value)
        let text = String(decoding: bytes, as: UTF8.self)
        let location = AidesCore.SourceLocation(address.id, version: address.version,
            position:"operation/collection/\(revision)/" + LocalImport.digest(bytes))
        let read = VerifiedEvidence.Read(operation:.read_operation, target:address, fingerprint:fingerprint,
            outcome:truncate ? .partial : keys.isEmpty ? .noMatch : .hit, points:[.init(location,text)])
        return (read,text)
    }
    @Test func onlyTheSameOrderedUnfilteredQueryCanComplete() throws {
        var proof = StoragePageSequence(target:target,revision:9,operation:"collection")
        let first = try page(["A","B"], offset:0)
        let last = try page(["C"], offset:2)
        let ok = try proof.accept(first.0,text:first.1,limitHint:nil)
        try #require(ok)
        #expect(!proof.complete)
        let bad = try [
            first, page(["B"],offset:2), page(["B","C"],offset:1), page([],offset:4),
            page(["C"],offset:2,revision:10), page(["C"],offset:2,other:AidesCore.SourceLocation(UUID())),
            page(["C"],offset:2,other:AidesCore.SourceLocation(target.id,version:8,position:target.position)),
            page(["C"],offset:2,other:AidesCore.SourceLocation(target.id,version:7,position:"other")),
            page(["C"],total:4,offset:2), page(["C"],offset:2,partial:false),
            page(["C"],offset:2,truncate:true), page(["C"],offset:2,extra:["sort":.string("title")]),
            page(["C"],offset:2,extra:["filter":.object(["tag":.string("blue")])]),
            (last.0,first.1)
        ]
        for (read, text) in bad {
            let accepted = try proof.accept(read,text:text,limitHint:2)
            #expect(!accepted && !proof.complete && proof.ids.count == 2)
        }
        let final = try proof.accept(last.0,text:last.1,limitHint:nil)
        try #require(final)
        #expect(proof.complete && proof.ids == ["A","B","C"])
        let extra = try page([],offset:4)
        let accepted = try proof.accept(extra.0,text:extra.1,limitHint:2)
        #expect(!accepted && proof.complete)
    }

    @Test func onlyEmptyPageZeroOfAZeroTotalProvesAnEmptyList() throws {
        var proof = StoragePageSequence(target:target,revision:9,operation:"collection")
        for (read,text) in try [page([],total:3,offset:4), page([],total:0,offset:2),
            page([],total:0,offset:0,partial:true),
            page([],total:0,offset:0,extra:["filter":.object(["title":.string("D")])]),
            page(["A","A"],total:2,offset:0)] {
            let accepted = try proof.accept(read,text:text,limitHint:2)
            #expect(!accepted && !proof.complete)
        }
        let empty = try page([],total:0,offset:0)
        let success = try proof.accept(empty.0,text:empty.1,limitHint:2)
        try #require(success)
        #expect(proof.complete && proof.ids.isEmpty)
    }
}
#endif
