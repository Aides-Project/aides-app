#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

/// Observe actual decoded /responses bodies. Local receipts and projected
/// references are deliberately checked independently.
@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct SubscriptionFieldWireTests {
    @Test(arguments: [false, true], [false, true])
    func answerFromSeparatePresenceReceipts(_ both: Bool, _ stopEarly: Bool) async throws {
        let names = both ? "任务和笔记" : "任务"
        let label = both ? "Lake" : "Kite"
        let question = both ? "\(names)里都查一下 \(label)，分别告诉我有没有。" : "只在\(names)里查一下 \(label)，告诉我有没有。"
        let row = Flagship.Single(id:"results",question:question,skill:"none",tables:["tasks","notes"])
        let result = try await Flagship.run(.tasks,.unrestricted,withSkill:false,single:row) { step,purpose,frame in
            let wire = String(decoding:frame.roles,as:UTF8.self)
            #expect(frame.pages.isEmpty)
            #expect(!["T17","T42","N17","N42","Quartz","2027-04-01"].contains(where:wire.contains))
            let count = both ? 2 : 1
            if purpose == .reply {
                let refs = frame.blocks.filter { $0.kind == .reference }
                let expected = stopEarly ? count - 1 : count
                #expect(refs.count == expected)
                for ref in refs {
                    let source = ref.label.lowercased().components(separatedBy:" · ").first
                    #expect(source == "tasks" || source == "notes")
                    let present = !both || source == "notes"
                    #expect(ref.text == (present ? #"{"matched":true}"# : #"{"matched":false}"#))
                }
                return "Controlled response."
            }
            guard step <= count - (stopEarly ? 1 : 0) else { return #"{"action":"answer"}"# }
            let target = step == 1 ? "tasks" : "notes"
            let op = try #require(frame.reads.first { $0.name.lowercased().contains(target) })
            return try RealComponentFixture.proposal(op.handle, ["filter":.object(["title":.string(label)])])
        }
        #expect(result.receipts.count == (both ? 2 : 1) - (stopEarly ? 1 : 0))
        if both || !stopEarly { #expect(result.events.contains("completed/insufficientEvidence") == stopEarly) }
        #expect(result.completed && result.pairedAnswer && result.answerMatchesWire)
    }

    @Test(arguments: Flagship.Package.allCases, ["found", "empty", "wrong", "detail", "titles"])
    func deliveredFields(_ table: Flagship.Package, _ mode: String) async throws {
        let noun = table == .tasks ? "任务" : "笔记"
        let value = mode == "empty" ? "Absent" : "Kite"
        let question = mode == "detail" ? Flagship.Question.directName.text(table) :
            mode == "titles" ? "按现在的顺序列出\(noun)标题，每次取两条，一直列到最后。" :
            "帮我查一下，\(noun)里有没有一条叫 \(value) 的？"
        let row = Flagship.Single(id:"fields",question:question,skill:"none",tables:[table.rawValue])
        let result = try await Flagship.run(table,.unrestricted,withSkill:false,single:row) { step, purpose, frame in
            let wire = String(decoding:frame.roles,as:UTF8.self)
            if mode != "detail" {
                let markers = table.ids + ["2027-04-0","Quartz","Drift","Spruce"]
                #expect(!markers.contains(where: wire.contains))
                #expect(frame.pages.isEmpty)
            }
            if purpose == .reply {
                let references = frame.blocks.filter { $0.kind == .reference }
                switch mode {
                case "detail":
                    #expect(frame.pages.flatMap(\.ids) == [table.ids[0]])
                    #expect(wire.contains(table == .tasks ? "2027-04-01" : "Quartz"))
                case "wrong": #expect(references.isEmpty)
                case "titles":
                    #expect(references.count == 2)
                    let pages = try references.map { try JSONDecoder().decode([String:[String]].self,from:Data($0.text.utf8)) }
                    #expect(pages == [["titles": Array(table.titles.prefix(2))], ["titles": [table.titles[2]]]])
                default:
                    #expect(references.map(\.text) == [mode == "empty" ? #"{"matched":false}"# : #"{"matched":true}"#])
                }
                return "Controlled response."
            }
            if mode == "titles" && step > 1 {
                #expect(!table.titles.contains(where: wire.contains))
            }
            guard let op = frame.reads.first, step == 1 || (step == 2 && mode == "titles") else {
                return #"{"action":"answer"}"#
            }
            var input: [String:CJ] = ["limit":.int(2)]
            if mode == "titles" { input["offset"] = .int((step-1)*2) }
            else { input["filter"] = .object(["title":.string(mode == "wrong" ? table.titles[1] : value)]) }
            return try RealComponentFixture.proposal(op.handle,input)
        }
        #expect(result.completed && result.pairedAnswer && result.answerMatchesWire)
        #expect(result.steps.last?.purpose == "reply")
        #expect(result.receipts.count == (mode == "titles" ? 2 : mode == "wrong" ? 0 : 1))
        if mode == "empty" || mode == "found" {
            #expect(!result.events.contains("completed/insufficientEvidence"))
        }
        let expected = mode == "titles" ? table.ids : ["found","detail"].contains(mode) ? [table.ids[0]] : []
        #expect(result.receipts.flatMap(\.ids) == expected)
    }
}
#endif
