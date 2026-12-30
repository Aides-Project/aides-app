#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Testing

@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct SubscriptionListCoverageTests {
    @Test(arguments: Flagship.Package.allCases,[false,true])
    func pagesAdvanceOnlyOnExplicitProposal(_ table: Flagship.Package, _ guide: Bool) async throws {
        for question in [Flagship.Question.unrestricted,.perPage,.directPages] {
            let result = try await Flagship.run(table,question,withSkill:guide) { step,purpose,frame in
                if purpose == .reply {
                    #expect(frame.titleReferences == [Array(table.titles.prefix(2)),[table.titles[2]]])
                    return frame.titleReferences.flatMap { $0 }.joined(separator:", ")
                }
                guard step <= 2, let action = frame.reads.first, frame.reads.count == 1 else {
                    return #"{"action":"answer"}"#
                }
                return try RealComponentFixture.proposal(action.handle,["offset":.int((step-1)*2),"limit":.int(2)])
            }
            #expect(result.receipts.map(\.titles) == [Array(table.titles.prefix(2)),[table.titles[2]]])
            #expect(result.receipts.allSatisfy { $0.ids.isEmpty && $0.partial && $0.total == 3 })
            #expect(result.steps.map(\.purpose) == ["lookup","lookup","lookup","reply"])
            #expect(result.calls == result.received && result.titleCounts == [1,1,1])
            #expect(result.completed && result.pairedAnswer && result.answerMatchesWire && !result.interrupted)
        }
    }

    @Test(arguments:[false,true],["stop","skip","overlap"])
    func requestedExtentCannotChangeAReceipt(_ all: Bool, _ mode: String) async throws {
        let text = "请显示任务标题，每页读取两条，" + (all ? "读到末尾。" : "读完第一页就停。")
        let request = Flagship.Single(id:"extent",question:text,skill:"tasks",tables:["tasks"])
        let result = try await Flagship.run(.tasks,.unrestricted,withSkill:false,single:request) { step,purpose,frame in
            if purpose == .reply { return frame.titleReferences.flatMap { $0 }.joined(separator:", ") }
            guard step == 1 || step == 2 && mode != "stop" else {
                return #"{"action":"answer"}"#
            }
            let tasks = frame.reads.filter { $0.name.contains(Flagship.Package.tasks.label) }
            try #require(tasks.count == 1)
            let action = try #require(tasks.first)
            let offset = step == 1 ? 0 : (mode == "skip" ? 4 : 1)
            return try RealComponentFixture.proposal(action.handle,["offset":.int(offset),"limit":.int(2)])
        }
        #expect(result.completed && result.pairedAnswer && result.answerMatchesWire && !result.interrupted)
        #expect(result.grants?["tasks"]?.selected == true && result.grants?["notes"]?.selected == false)
        #expect(result.grants?["notes"]?.frozen == true)
        #expect(result.steps.first?.readTables?.sorted() == ["notes","tasks"])
        #expect(result.receipts.allSatisfy { $0.table == "tasks" })
        #expect(result.receipts.first?.titles == ["Kite","Cedar"])
        #expect(result.receipts.count == (mode == "stop" ? 1 : 2))
        #expect(result.receipts.allSatisfy { $0.partial && $0.total == 3 && $0.ids.isEmpty })
        if mode == "skip" { #expect(result.receipts.last?.titles.isEmpty == true) }
        if mode == "overlap" { #expect(result.receipts.last?.titles == ["Cedar","Pine"]) }
    }
}
#endif

#if DEBUG
struct StoragePageSequenceTests {
    let action = SubagentPagedScopeTests.action()
    var target: AidesCore.SourceLocation { action.location }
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
    @Test func onlyTheSameUnfilteredFirstPageSupportsContinuation() throws {
        let proof = try RecordRestriction(action,input:.object(["limit":.int(2)]),column:nil,local:true)
        let first = try page(["A","B"],offset:0)
        func next(_ pair: (VerifiedEvidence.Read,String)) throws -> CJ? {
            let raw = try AppJSON.decoder().decode(CJ.self,from:Data(pair.1.utf8))
            return try proof.continuation(pair.0,result:raw)
        }
        #expect(try next(first) == .object(["limit":.int(2),"offset":.int(2)]))
        let other = SubagentPagedScopeTests.action().location
        let denied = try [
            page(["A","B"],offset:0,other:other),
            page(["A","B"],offset:0,revision:10),
            page(["A","B"],offset:0,extra:["sort":.string("title")]),
            page(["A","B"],offset:0,extra:["filter":.object(["title":.string("Kite")])]),
            page(["A","B"],offset:0,truncate:true),
            page(["A","B"],offset:0,partial:false),
            page(["A","A"],offset:0),
            page(["A"],offset:0),
            page(["A","B"],total:2,offset:0),
            page(["B","C"],total:4,offset:1),
            page([],total:0,offset:0)
        ]
        for invalid in denied { #expect(try next(invalid) == nil) }
    }

    @Test func emptyPageDoesNotProveEmptySource() throws {
        let proof = try RecordRestriction(action,input:.object(["limit":.int(2),"offset":.int(2)]),column:nil,local:true)
        let empty = try page([],total:1,offset:2)
        let result = try proof.project(AppJSON.decoder().decode(CJ.self,from:Data(empty.1.utf8)))
        #expect(result["total"] == .int(1) && result["partial"] == .bool(true))
        #expect(result["items"] == .array([]))
    }
}
#endif
