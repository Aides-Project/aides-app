import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct HistoryPrecisionTests {
    @Test func keyedCorrectionRemainsVerifiableBeyondAdjacentTurns() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture:f)
        let first = try await chat.reply("生产单 VL-54 首件用 BV42。",answer:"OK.")
        func advance(_ range: Range<Int>) async throws {
            for i in range {
                try await chat.reply("Progress \(i)", answer: String(repeating:"data ",count:1030)+String(i))
            }
        }
        try await advance(0..<5)
        let correction = "生产单 VL-54 的首件改为 TN82。"
        let update = try await chat.reply(correction,peer:true,answer:"OK.")
        #expect(update.plan.trace.localHistory?[first.claim.run.id] != nil)
        try await advance(5..<29)
        let claim = try await chat.submit("What is the current label for VL-54?")
        let plan = try await chat.plan(claim)
        let cited = try #require(plan.trace.sources.first { $0.location.id == update.claim.origin })
        #expect(cited.kind == .history)
        #expect(try plan.input.reviewableText().contains(correction))
        let state = await chat.service.store.snapshot()
        let policy = DispatchPolicy(claim:claim,model:f.model,plan:plan,registry:chat.registry)
        for _ in 0..<3 { try policy.validate(state) }
        for id in [first.claim.origin,update.claim.origin] {
            var revoked = state
            try revoked.editMemory(.init(revoked.contextRevision ?? 0,.exclude(id,true)),device:f.peer)
            #expect(throws: ApprovalExpired.self) { try policy.validate(revoked) }
        }
        try await chat.complete(claim,plan)
        let final = await chat.service.store.snapshot()
        guard case let .text(value) = try final.citation(claim.run.id,key:cited.id) else {
            Issue.record("Missing original")
            return
        }
        #expect(value == correction)
    }

    @Test func onlyActualIdentifiersHaveIdentifierWeight() {
        for term in ["一个","一下","周二","七月","first-aid","2024-11-21","12:30"] {
            let score = HistoryQuery(term).score(term)
            #expect(score > 0 && score < 512, "\(term) scored \(score)")
        }
        let search = HistoryQuery("找一下入口标志 ＲＡ－１９７")
        #expect(search.score("入口是 RA-197") >= 512)
        #expect(search.score("找一下外卖") < 512)
        #expect(search.score("ra-197b") == 0)
        #expect(HistoryQuery("甲").score("甲板") > 0)
        #expect(HistoryQuery("行程 西区a4的通知").score("A4") >= 512)
        #expect(HistoryQuery("T83").score("T83"+String(repeating:"x",count:150)) == 0)
        #expect(HistoryQuery("查一下备件号 ST17").score("ST17") > HistoryQuery("查一下备件号 ST17").score("查一下待办"))
    }

    @Test func aGapRequiresAnIndependentlyNamedSubject() {
        let topic = "纸张代号"
        let value = "本项目的纸张代号更正为 WX18。"
        #expect(!TaskContext.namesFact("本项目的预算是多少？",topic:topic,value:value))
        #expect(TaskContext.namesFact("本项目的纸张代号是什么？",topic:topic,value:value))
        #expect(TaskContext.namesFact("查 WX18",topic:topic,value:value))
        #expect(!TaskContext.namesFact("What is the project code?",topic:"Schedule",value:"The project is due."))
    }
}
