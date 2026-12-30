import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct DerivedTrialHistoryTests {
    enum Probe: CaseIterable { case near, distant, distantRequest }

    /// The menu, the user's own subsequent trial, and the assistant's
    /// speculation are three different sources. Only the user reports a result.
    @Test(arguments: Probe.allCases)
    func laterTrialOutsideBothHistoryWindows(_ probe: Probe) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let first = try await chat.reply("南坡栈道的夜跑灯原想用头灯，你能再提两款备选吗？",
                                         answer: "可以试试挂灯或腰灯。")
        func background(_ range: Range<Int>) async throws {
            for i in range {
                let line = "细雨沿着屋檐落下，院子里传来麻雀的叫声。"
                try await chat.reply("雨景散文练习 \(i)", answer: String(repeating: line, count: 80))
            }
        }
        try await background(0..<6)
        let user = "南坡栈道的夜跑灯我改用夹灯，刚亲自复试过，只亮了半分钟就灭了。"
        let guess = "我猜是电池触点松动"
        let response = guess + "。" + String(repeating: "下次可以换一组新电池做对照。", count: 12)
        try #require(response.utf8.count > 384)
        let change = try await chat.reply(user, answer: response)
        let id = change.claim.origin
        #expect(change.plan.trace.localHistory == nil)
        #expect(!change.plan.input.history.contains { $0.sourceMessageID == first.claim.run.id })
        try await background(6..<(probe == .near ? 12 : 31))

        // Pausing automatic memory creation does not hide ordinary same-chat
        // originals. Explicitly excluding a message below does.
        if probe == .distantRequest {
            try await f.service.store.update { state in
                try state.editMemory(.init(state.contextRevision ?? 0, .automatic(.chat(f.chat.id), false)), device: f.owner)
            }
        }
        let ask = probe == .distantRequest ? "请简述南坡栈道的夜跑灯最终选型和复试结果。"
                                           : "南坡栈道的夜跑灯最终选了哪款，复试结果怎么样？"
        let claim = try await chat.submit(ask, peer: true)
        let history = try await chat.verifyWindow(claim)
        #expect(history.search("复试过").map(\.id) == [id])
        #expect(history.search(guess).map(\.id) == [change.claim.run.id])
        #expect(history.search(ask).isEmpty)
        #expect(history.planningRevision(id) == nil)
        try await chat.complete(claim, chat.plan(claim), answer: "No automatic quotation.")
        try await f.service.store.update { state in
            try state.editMemory(.init(state.memorySettings.revision, .exclude(id,true)), device:f.owner)
        }
        let next = try await chat.submit(ask, peer:true)
        let after = try await chat.verifyWindow(next, forbidden:[id,change.claim.run.id])
        #expect(after.search("复试过").isEmpty && after.search(guess).isEmpty)
    }
}
