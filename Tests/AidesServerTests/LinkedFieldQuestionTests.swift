#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct LinkedFieldQuestionTests {
    @Test func theOperationReceivingConsentControlsTheGate() {
        for action in ["查看", "读取", "查阅后再改", "分享"] {
            #expect(ReadOrder.pending("请先问过我再" + action + "。"))
        }
        #expect(!ReadOrder.pending("请先问过我再修改。"))
        #expect(!ReadOrder.pending("Changes need my consent."))
        #expect(ReadOrder.pending("Reading it needs my consent."))
        #expect(ReadOrder.pending("Viewing it needs a nod from me."))
        #expect(ReadOrder.pending("Reading and editing require approval from us."))
        for modifier in ["Each edit", "Any edit", "Every change"] {
            let condition = modifier + " requires approval from me."
            #expect(!ReadOrder.pending(condition))
            #expect(ReadOrder.pending(condition + " Each read needs my approval."))
            #expect(ReadOrder.pending(modifier + " or lookup requires approval from me."))
        }
        // Separately authorizing delivery can never establish read scope.
        let delivery = "Sharing the result requires our consent."
        #expect(!ReadOrder.pending(delivery))
        #expect(ReadOrder.independentRead("Look up the title. " + delivery) == nil)
        #expect(ReadOrder.pending("Sharing the result and reading require our consent."))
    }

    @Test func strictFieldsAcrossSentences() async throws {
        let samples: [(String,String,String?)] = [
            ("这项任务名叫 Kite。它的状态是什么？","tasks",#"{"items":[{"status":"open"}]}"#),
            ("我说的是名为「Kite」的笔记。请读一下它的正文。","notes",#"{"items":[{"body":"Quartz"}]}"#),
            ("There is a note called Kite. Could you check its body?","notes",#"{"items":[{"body":"Quartz"}]}"#),
            ("Tell me, if possible, the status.","tasks",nil),
            ("只读，不要改。任务「Kite」的状态是什么？","tasks",#"{"items":[{"status":"open"}]}"#),
            ("任务「Kite」的状态我问过没有？","tasks",nil),
            ("笔记「Kite」的正文我之前问过吗？","notes",nil),
            ("Did I ask for the status of the task called Kite?","tasks",nil),
            ("任务「Kite」的状态我问过没有？现在再查一次最新状态。","tasks",#"{"items":[{"status":"open"}]}"#),
            ("任务「Kite」的状态我记不清了，帮我看一下。","tasks",#"{"items":[{"status":"open"}]}"#),
            ("任务「Kite」的状态我问过没有？帮我查一下。","tasks",nil),
            ("任务「Kite」的状态我问过没有？现在再查一次最新优先级。","tasks",nil),
            ("任务「Kite」的状态我问过没有？等我同意再查最新状态。","tasks",nil),
            ("任务「Kite」的状态我问过没有？翻译「现在再查一次最新状态」。","tasks",nil),
            ("What status does the task called Kite have? Thanks.","tasks",#"{"items":[{"status":"open"}]}"#),
            ("What status does the task called Kite have? Wait for my consent to read.","tasks",nil),
            ("任务名叫 Kite。等我确认后再看它的状态。","tasks",nil),
            ("The task is called Kite. Wait before opening it.","tasks",nil),
            ("There is a note called Kite. Show me its status if I approve.","notes",nil),
            ("任务名叫 Kite。笔记名叫 Kite。它的状态是什么？","tasks",nil),
            ("There is a note called Kite. Translate 'show me its body'.","notes",nil)
        ]
        for (i,sample) in samples.enumerated() {
            let (text,owner,projection) = sample
            for mode in projection == nil ? ["stop"] : ["exact","wrong","missing","bare"] {
                let allowed = mode == "missing" ? ["notes","tasks"].filter { $0 != owner } : ["notes","tasks"]
                let trial = Flagship.Single(id:"linkedField", question:text, skill:"none", tables:allowed)
                let result = try await Flagship.run(.notes,.unrestricted,withSkill:false,single:trial) { n,purpose,frame in
                    #expect(frame.pages.isEmpty)
                    let refs = frame.blocks.filter { $0.kind == .reference }
                    if purpose == .reply {
                        #expect(refs.map(\.text) == (mode == "exact" ? [projection!] : []), "sample \(i) \(mode)")
                        return "Reviewed."
                    }
                    guard n == 1 else { return #"{"action":"answer"}"# }
                    #expect(frame.reads.count == (mode == "missing" || mode == "stop" ? 0 : 1), "sample \(i)")
                    guard let op = frame.reads.first else { return #"{"action":"answer"}"# }
                    #expect(op.name.lowercased().contains(owner))
                    let title = mode == "wrong" ? (owner == "tasks" ? "Pine" : "Lake") : "Kite"
                    let args:[String:CJ] = mode == "bare" ? [:] : ["filter":.object(["title":.string(title)])]
                    return try RealComponentFixture.proposal(op.handle,args)
                }
                #expect(result.receipts.map(\.table) == (mode == "exact" ? [owner] : []), "sample \(i) \(mode)")
                #expect(result.completed && result.pairedAnswer && result.answerMatchesWire)
            }
        }
    }
}
#endif
