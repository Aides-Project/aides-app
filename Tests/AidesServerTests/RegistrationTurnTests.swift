import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// Reported facts remain user text. No fixture supplies a device grant or
/// a successful write. Even an assistant claiming success is not evidence.
struct RegistrationTurnTests {
    @Test(arguments: [
        "我已登记并保存了入场安排，凭条是 ZM49。",
        "我已在服务台登记并保存了入场安排，凭条是 ZM49。",
        "我已经在服务台登记并保存了入场安排，凭条是 ZM49。",
        "年鉴目录已校完。系统显示保存成功，凭条是 ZM49。",
        "The index document was checked. The save succeeded. Ticket ZM49.",
        "我上周在接待处把交接顺序保存好了，凭条是 ZM49。",
        "凭条 ZM49 对应的是我昨天保存的那一项。",
        "我已经在前台登记了，凭条号 ZM49。",
        "凭条是 ZM49。回执上写着“请保存好凭条”。",
        "My ticket is ZM49. The notice reads “Save this slip.”"
    ])
    func peerCanRecallTheOriginalButNoDeviceResult(_ report: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let sent = try await chat.reply(report, answer: "Noted.")
        let state = await chat.service.store.snapshot()
        let pin = try #require(state.context.requests[sent.claim.run.id])
        let turn = try #require(pin.deviceTurn)
        #expect(turn.action == nil && turn.target == nil && !turn.clarify && turn.grantVersion == nil)
        #expect(!sent.plan.trace.restricted && sent.plan.verifiedIDs.isEmpty)
        let follow = try await chat.submit("我的凭条号是什么？", peer: true)
        let plan = try await chat.plan(follow)
        #expect(plan.input.history.contains {
            $0.role == .user && $0.sourceMessageID == sent.claim.origin && $0.text == report
        })
        #expect(plan.verifiedIDs.isEmpty && plan.dependencies.lookup.isEmpty)
        var updated = await chat.service.store.snapshot()
        let dispatch = DispatchPolicy(claim: follow, model: f.model, plan: plan, registry: chat.registry)
        try dispatch.validate(updated)
        try updated.editMemory(.init(updated.contextRevision ?? 0, .exclude(sent.claim.origin, true)), device: f.peer)
        #expect(throws: ApprovalExpired.self) { try dispatch.validate(updated) }
    }

    @Test func ordinaryWordsDoNotBecomeAnOperationOrReceipt() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let sent = try await chat.reply("你是否登记并保存了入场安排？", answer: "Done.")
        let state = await chat.service.store.snapshot()
        let pin = try #require(state.context.requests[sent.claim.run.id])
        #expect(pin.deviceTurn?.clarify == false && !sent.plan.dependencies.deviceOperation && sent.plan.verifiedIDs.isEmpty)
        let ask = try await chat.submit("Did that succeed?", peer: true)
        let plan = try await chat.plan(ask)
        #expect(plan.verifiedIDs.isEmpty && !plan.dependencies.deviceOperation)
        func resolve(_ text: String, device: UUID? = nil) throws -> DeviceTurn {
            try Policy().resolveTurn(pin, text: text, selected: device, cloud: false, in: state)
        }
        for text in [
            "我需要你登记并保存入场安排。", "我已登记并保存了初版，请保存新版。",
            "我已在服务台等你登记并保存凭条。", "我已经在服务台等你登记并保存凭条。",
            "我已经在服务台登记并保存了入场安排，请再保存一份。",
            "我已保存目录。", "年鉴目录已校完。系统显示保存成功。请保存一份副本。",
            "请核对目录。系统显示保存成功。", "上次已保存在 draft.txt。",
            "The index document was checked. Save the other one.",
            "Check the document first. The save succeeded.",
            "我昨天保存的那一项请另存，另外保存今天的。",
            "请照做：“登记并保存”。", "回执上写着“请保存好凭条”，请照做。",
            "The notice reads “Save this slip.” Please do that now."
        ] {
            let request = try resolve(text)
            #expect(request.action == nil && !request.clarify && request.target == nil, "\(text)")
        }
        let here = try resolve("我已登记并保存了入场安排，请在这台电脑保存副本。")
        #expect(here.action == nil && here.target == nil && here.grantVersion == nil)
        let selected = try resolve("我已登记并保存了入场安排。", device: f.peer)
        #expect(selected.action == nil && selected.target == f.peer && selected.grantVersion == nil)
    }
}
