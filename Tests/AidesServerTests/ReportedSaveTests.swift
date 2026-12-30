import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ReportedSaveTests {
    @Test(arguments: [
        "我把校样保存了，批号是 RP70，还没送印。",
        "我已经把初稿保存为草稿，批号是 RP70。",
        "批号 RP70 的初稿已保存，等我确认。",
        "我刚在前台保存了登记结果，批号是 RP70。",
        "我把校样保存到收藏里了，批号是 RP70。",
        "我登记的批号是 RP70，登记结果：保存成功。",
        "记录显示校样保存成功，批号 RP70。",
        "我登记了 RP70，今天还没送印。",
        "I saved the first draft. The batch number was RP70.",
        "The log shows the save succeeded. Batch RP70.",
        "I registered the sample as RP70 yesterday.",
        "请翻译“请保存初稿”，批号 RP70 不用翻译。",
        "Translate “Save the first draft” into French. Keep the batch label RP70."
    ])
    func statementIsReplayableButNotAReceipt(_ text: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let first = try await chat.reply(text, answer: "OK.")
        let state = await chat.service.store.snapshot()
        let turn = try #require(state.context.requests[first.claim.run.id]?.deviceTurn)
        #expect(turn.action == nil)
        #expect(!turn.clarify && turn.target == nil && turn.grantVersion == nil)
        #expect(first.plan.verifiedIDs.isEmpty && !first.plan.dependencies.deviceOperation)
        #expect(!first.plan.trace.restricted)
        let claim = try await chat.submit("上一条我提到的批号是什么？", peer: true)
        let plan = try await chat.plan(claim)
        #expect(plan.input.history.contains {
            $0.sourceMessageID == first.claim.origin && $0.role == .user && $0.text.contains("RP70")
        })
        #expect(plan.verifiedIDs.isEmpty && plan.dependencies.lookup.isEmpty)
        let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
        var current = await chat.service.store.snapshot()
        try policy.validate(current)
        try current.editMemory(.init(current.contextRevision ?? 0, .exclude(first.claim.origin, true)), device: f.peer)
        #expect(throws: ApprovalExpired.self) { try policy.validate(current) }
    }

    @Test(arguments: [
        "你已经保存校样了吗？", "不确定是否已保存，等我确认。",
        "Did you save the proof?", "It is not clear whether the save succeeded.",
        "我已登记批号，请保存校样。", "登记结果：保存成功，请把底稿也保存。",
        "The log shows the save succeeded. Save the next draft too."
    ])
    func uncertainOrAdditionalActionDoesNotBecomeAReceipt(_ text: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let sent = try await chat.reply(text, answer: "No receipt.")
        let state = await chat.service.store.snapshot()
        let turn = try #require(state.context.requests[sent.claim.run.id]?.deviceTurn)
        #expect(!turn.clarify && turn.target == nil && turn.grantVersion == nil)
        #expect(!sent.plan.dependencies.deviceOperation && sent.plan.verifiedIDs.isEmpty)
        let next = try await chat.submit("What was the last result?", peer: true)
        let plan = try await chat.plan(next)
        #expect(!plan.dependencies.deviceOperation && plan.verifiedIDs.isEmpty)
    }

    @Test func ordinarySavesDoNotCreateFileOperationsOrOverrideDeviceSelection() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let claim = try await chat.submit("请保存校样。")
        let state = await chat.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let plan = try await chat.plan(claim)
        #expect(!plan.dependencies.deviceOperation && plan.verifiedIDs.isEmpty)
        func resolve(_ text: String, target: UUID? = nil, cloud: Bool = false) throws -> DeviceTurn {
            try Policy().resolveTurn(pin, text: text, selected: target, cloud: cloud, in: state)
        }
        for text in [
            "已将校样发给你请保存。", "请保存了，再告诉我。",
            "先保存好了再告诉我。", "请保存已确认的版本。", "上周说过要保存，这次请照办。",
            "我把第一版保存了，请再保存校样。", "校样已保存，另将清单保存。",
            "把“请保存初稿”翻译后保存。", "请保存一份“保存初稿”的译文。",
            "Save the first draft.", "I saved a copy. Please save the update.",
            "Translate “Save this draft” and save the translation."
        ] {
            let turn = try resolve(text)
            #expect(turn.action == nil && !turn.clarify && turn.target == nil, "\(text)")
        }
        let report = "初稿已保存，批号是 RP70。"
        #expect(try resolve(report, cloud: true).action == nil)
        let selected = try resolve(report, target: f.peer)
        #expect(selected.action == nil && selected.target == f.peer)
        let here = try resolve("初稿已保存到这台电脑。")
        #expect(here.action == nil && here.target == nil)
        for text in ["保存成功，请在本机保存备份。", "The save succeeded. Save a backup on this Mac."] {
            let write = try resolve(text)
            #expect(write.action == nil && write.target == nil && write.grantVersion == nil)
        }
        #expect(try resolve("记录显示保存成功，请读取文件。").action == nil)
    }
}
