#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct PresenceStopTests {
    enum Pattern: CaseIterable, Sendable {
        case both, together, separate, dropped, changed, revised, incomplete
    }

    @Test(arguments: Pattern.allCases)
    func answerOnlyFromTheVerifiedPredicate(_ pattern: Pattern) async throws {
        let replacement = [.changed,.dropped,.revised].contains(pattern)
        let title = replacement ? "Orchid" : "Lake"
        let query = replacement
            ? "查任务和笔记两个清单。想查的是 Orchid，不是 Kite。分别说有没有，不用告诉我内容。"
            : "Check Notes and Tasks separately for an entry titled Lake. Tell me which lists have it."
        let row = Flagship.Single(id:"predicate",question:query,skill:"none",tables:["tasks","notes"])
        let rejected = pattern == .dropped || pattern == .changed
        let result = try await Flagship.run(.tasks,.unrestricted,withSkill:false,single:row) { step,purpose,frame in
            #expect(frame.pages.isEmpty)
            let refs = frame.blocks.filter { $0.kind == .reference }
            for ref in refs {
                let name = ref.label.components(separatedBy:" · ").first?.lowercased()
                try #require(name == "notes" || name == "tasks")
                #expect(ref.text == (name == "notes" ? #"{"matched":true}"# : #"{"matched":false}"#))
            }
            if purpose == .reply {
                #expect(refs.count == (rejected ? 0 : pattern == .incomplete ? 1 : 2))
                return "Reviewed."
            }
            if step > 2 || (step > 1 && (rejected || pattern == .incomplete)) { return #"{"action":"answer"}"# }
            var reads = [[String:Any]]()
            for table in ["notes","tasks"] {
                if step == 1 && (pattern == .separate || pattern == .incomplete) && table == "tasks" { continue }
                guard let op = frame.reads.first(where: { $0.name.lowercased().contains(table) }) else { continue }
                var input = [String:Any]()
                if pattern != .dropped { input["filter"] = ["title":pattern == .changed ? "Kite" : title] }
                if step == 2 { input["limit"] = 1 }
                reads.append(["op":"read_operation","handle":op.handle,"input":input])
                if pattern == .together && step == 1 && table == "notes" {
                    input["limit"] = 1
                    reads.append(["op":"read_operation","handle":op.handle,"input":input])
                }
            }
            if reads.isEmpty { return #"{"action":"answer"}"# }
            return String(decoding:try JSONSerialization.data(withJSONObject:["requests":reads]),as:UTF8.self)
        }
        let expected = rejected ? 0 : pattern == .incomplete ? 1 : 2
        print("presence-stop \(pattern) calls=\(result.steps.count) receipts=\(result.receipts.count) menu=\(result.menuReady) events=\(result.events)")
        #expect(result.receipts.count == expected)
        #expect(result.completed && result.pairedAnswer && result.answerMatchesWire)
        if !rejected {
            #expect(Set(result.receipts.map(\.table)).count == expected)
            #expect(result.receipts.flatMap(\.ids) == [replacement ? "N93" : "N42"])
            if pattern != .incomplete {
                #expect(result.steps.count == (pattern == .separate ? 3 : 2))
                #expect(result.events.last == "completed")
            } else { #expect(result.events.contains("completed/insufficientEvidence")) }
        }
    }
}
#endif
