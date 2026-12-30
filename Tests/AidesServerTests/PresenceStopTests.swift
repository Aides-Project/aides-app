#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct PresenceStopTests {
    @Test(arguments: ["tasks","notes"], [false,true])
    func collectionAndNounMustAgree(_ name: String, _ mismatch: Bool) async throws {
        let table = name == "tasks" ? "Tasks" : "Notes"
        let category = (name == "tasks") != mismatch ? "task" : "note"
        let question = mismatch ? "Can you find a \(category) titled Kite in \(table)?"
                                : "Is there a \(category) titled Kite in \(table)?"
        let row = Flagship.Single(id:"scope",question:question,skill:"none",tables:["notes","tasks"])
        let result = try await Flagship.run(.tasks,.unrestricted,withSkill:false,single:row) { step,purpose,frame in
            #expect(frame.pages.isEmpty)
            if purpose == .reply {
                let refs = frame.blocks.filter { $0.kind == .reference }
                #expect(refs.count == (mismatch ? 0 : 1))
                #expect(refs.allSatisfy { $0.text == #"{"matched":true}"# })
                #expect(refs.allSatisfy { $0.label.hasSuffix("verified exact title filter from this request") })
                return "Reviewed."
            }
            guard step == 1, let action = frame.reads.first(where:{ $0.name.contains(table) }) else {
                return #"{"action":"answer"}"#
            }
            return try RealComponentFixture.proposal(action.handle,["filter":.object(["title":.string("Kite")])])
        }
        let menu = result.steps.first?.readTables ?? []
        print("two-address \(name) conflict=\(mismatch) offered=\(menu.count) receipts=\(result.receipts.count)")
        #expect(menu == (mismatch ? [] : [name]))
        #expect(result.receipts.map(\.table) == (mismatch ? [] : [name]))
        #expect(result.pairedAnswer && result.answerMatchesWire)
    }

    enum ScalarProbe: CaseIterable, Sendable {
        case oneThenDefault, defaultThenOne, both, absent, wrong, broad
    }

    @Test(arguments: ScalarProbe.allCases)
    func titleProofTravelsWithOnlyTheRequestedField(_ mode: ScalarProbe) async throws {
        let absent = mode == .absent
        let rejected = mode == .wrong || mode == .broad
        let title = absent ? "Willow" : "Pine"
        let question = "只查任务中题为「\(title)」的记录的状态。不要查笔记，也不要启动子助手。"
        let row = Flagship.Single(id:"proof", question:question, skill:"none", tables:["tasks","notes"])
        let result = try await Flagship.run(.tasks,.unrestricted,withSkill:false,single:row) { step,purpose,frame in
            #expect(frame.pages.isEmpty)
            let refs = frame.blocks.filter { $0.kind == .reference }
            if purpose == .reply {
                #expect(refs.count == (rejected ? 0 : 1))
                for ref in refs {
                    #expect(ref.label.hasPrefix("Tasks"))
                    #expect(ref.label.contains("verified exact title filter from this request"))
                    #expect(ref.text == (absent ? #"{"matched":false}"# : #"{"items":[{"status":"open"}]}"#))
                }
                return "Reviewed."
            }
            guard step <= 2, (!rejected || step == 1), let op = frame.reads.first else {
                return #"{"action":"answer"}"#
            }
            #expect(frame.reads.count == 1 && op.name.contains("Tasks"))
            let widths = mode == .both ? [true,false] : [(step == 1) != (mode == .defaultThenOne)]
            let actions = widths.map { narrow -> [String:Any] in
                var input = [String:Any]()
                if mode != .broad { input["filter"] = ["title":mode == .wrong ? "Kite" : title] }
                if narrow { input["limit"] = 1 }
                return ["op":"read_operation","handle":op.handle,"input":input]
            }
            return String(decoding:try JSONSerialization.data(withJSONObject:["requests":actions]),as:UTF8.self)
        }
        print("scalar-proof \(mode) calls=\(result.steps.count) receipts=\(result.receipts.count) events=\(result.events)")
        #expect(result.steps.first?.readTables == ["tasks"])
        #expect(result.receipts.map(\.table) == (rejected ? [] : ["tasks"]))
        #expect(result.receipts.flatMap(\.ids) == (absent || rejected ? [] : ["T93"]))
        if !rejected {
            #expect(result.steps.count == 2)
            #expect(result.events.last == "completed")
            #expect(result.pairedAnswer && result.answerMatchesWire)
        }
    }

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
                #expect(ref.label.hasSuffix("verified exact title filter from this request"))
                #expect(!ref.label.contains(title))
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
