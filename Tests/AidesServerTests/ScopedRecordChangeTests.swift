#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

/// The provider can choose a bad table, an old literal or an unfiltered page.
/// A missing offer is a failure on every positive arm, including an empty hit.
@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct ScopedRecordChangeTests {
    enum Proposal: String, CaseIterable { case exact, previous, broad, other }
    @Test(arguments: Proposal.allCases)
    func oneTarget(_ proposal: Proposal) async throws {
        for (text,new,old,skill,ids) in [
            ("原本想看 Kite 那篇笔记，改成查 Orchid 的正文吧。","Orchid","Kite","notes",["N93"]),
            ("原本想看 Kite 那篇笔记，改成查 Lake 的正文吧。","Lake","Kite","notes",["N42"]),
            ("Please check Notes for a note titled Cedar and tell me if there's no match.","Cedar","Kite","none",[]),
            ("之前想读 Lake 那篇笔记，改为看 Kite 的正文。","Kite","Lake","none",["N17"]),
            ("Check Notes for a note named Kite and tell me if there is no match.","Kite","Lake","none",["N17"])
        ] {
            let row = Flagship.Single(id:"scope", question:text, skill:skill, tables:proposal == .other || new == "Kite" ? ["tasks","notes"] : ["notes"])
            let result = try await Flagship.run(.notes,.unrestricted,withSkill:false,single:row) { n,purpose,frame in
                if purpose == .reply {
                    if proposal == .exact && !text.hasPrefix("Please") && !text.hasPrefix("Check") {
                        let refs = frame.blocks.filter { $0.kind == .reference }
                        let table = RealComponentFixture.Package.notes
                        let index = try #require(table.titles.firstIndex(of:new))
                        let body = try #require(table.records[index]["body"])
                        let visible = CJ.object(["items":.array([.object(["body":body])])])
                        let ref = try #require(refs.count == 1 ? refs.first : nil)
                        #expect(try JSONDecoder().decode(CJ.self, from:Data(ref.text.utf8)) == visible)
                    }
                    return "Controlled reply."
                }
                guard n == 1, let action = frame.reads.first(where:{
                    $0.name.lowercased().contains(proposal == .other ? "tasks" : "notes")
                }) else { return #"{"action":"answer"}"# }
                var input: [String:CJ] = ["limit":.int(2)]
                if proposal != .broad { input["filter"] = .object(["title":.string(proposal == .previous ? old : new)]) }
                return try RealComponentFixture.proposal(action.handle,input)
            }
            let offers = result.steps.flatMap { $0.readTables ?? [] }
            let received = result.receipts.flatMap(\.ids)
            let final = result.steps.last?.wirePages ?? []
            print("scope-change \(proposal.rawValue) title=\(new) offers=\(offers) count=\(result.receipts.count) visible=\(final.count)")
            #expect(result.completed && result.pairedAnswer && result.answerMatchesWire)
            #expect(!offers.contains("tasks"))
            if proposal == .exact {
                #expect(offers.first == "notes")
                #expect(received == ids && result.receipts.count == 1)
                #expect(result.receipts.first?.total == ids.count)
                if text.hasPrefix("Please") || text.hasPrefix("Check") {
                    #expect(final.isEmpty && result.steps.last?.wireMatches == [!ids.isEmpty])
                    #expect(!result.events.contains("completed/insufficientEvidence"))
                } else {
                    #expect(final.isEmpty) // No raw record. The sole projected body is checked above.
                }
            } else {
                #expect(received.isEmpty && result.receipts.isEmpty && final.isEmpty)
            }
        }
    }

    @Test func uncertainOrWithdrawn() async throws {
        for text in ["原本想看 Kite 那篇笔记，不要改成查 Lake 的正文。",
                     "之前想读 Kite 那篇笔记，如果批准就改为看 Lake 的正文。",
                     "请解释“之前想读 Kite 那篇笔记，改为看 Lake 的正文。”",
                     "Don't check Notes for a note titled Kite and tell me if there's no match.",
                     "Please check Notes for a task titled Kite and tell me if there's no match.",
                     "Please check Notes for a note titled Kite and tell me if there's no match, or check Tasks."] {
            let row = Flagship.Single(id:"uncertain", question:text, skill:"none", tables:["tasks","notes"])
            let result = try await Flagship.run(.notes,.unrestricted,withSkill:false,single:row) { n,purpose,frame in
                if purpose == .reply { return "No evidence." }
                guard n == 1, let action = frame.reads.first else { return #"{"action":"answer"}"# }
                return try RealComponentFixture.proposal(action.handle,["limit":.int(2),"filter":.object(["title":.string("Kite")])])
            }
            #expect(result.receipts.isEmpty && result.steps.last?.wirePages.isEmpty == true)
        }
    }
}
#endif
