import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

extension AgentScaleTests {
    @Test(arguments: [
        ("For the quiet shift read 4 rows. For the live shift read 8 rows.", "Switch to the quiet shift.", 4),
        ("For the live shift read 8 rows. For the quiet shift read 4 rows.", "Switch to the quiet shift.", 4),
        ("For the live shift use limit eight. For the quiet shift use limit four.", "Switch to the quiet shift.", 4),
        ("For the quiet shift use limit 4. For the live shift use limit 8.", "Switch to the quiet shift.", 4),
        ("静态班取前四条记录，动态班取前八条记录。", "现在改用静态班。", 4),
        ("For the quiet shift read four rows. For the live shift read eight rows.", "Use the live shift.", 8),
        ("For the quiet shift read four rows. For the live shift read eight rows.", "Switch to the quiet shift plus.", 0),
        ("For the quiet shift use limit 4. For the live shift use limit 8.", "Use the spare shift.", 0),
        ("For the quiet shift read 4 rows. For the quiet shift read 8 rows.", "Use the quiet shift.", 0),
        ("For the quiet shift read 4 rows. For the live shift read 8 rows.", "Perhaps the quiet shift?", 0)
    ])
    func verifiedMethodChoice(_ guide: String, _ decision: String, _ allowed: Int) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await install(1, enabled: 1, perPackage: 1, on: f, guidance: guide, paged: true,
                          supplement: "Check the selected ledger.")
        let chat = ContinuityConversation(fixture: f)
        let store = f.service.store
        let chinese = guide.contains("条")
        try await chat.reply(chinese ? "请选动态班。" : "Use the live shift.", answer: "OK.")
        try await chat.reply(decision, answer: "Actually the quiet shift means eight rows.")
        let initial = await store.snapshot()
        var selected = TurnSelection(revision: initial.contextRevision ?? 0)
        selected.modelID = f.model.id
        selected.skill = try #require(initial.bindings?.first { $0.kind == .skill }?.id)
        let question = chinese ? "请按前次约定的班和已选的方法查看 Catalog 0。" :
            "Use the Reading guide for the agreed shift. Check Catalog 0."
        let claim = try await chat.submit(question, peer: true, selection: selected)
        let state = await store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        let live = fixedState(state)
        var turn = try await TurnSession(pin, latest: live, work: claim.run, model: f.model,
            registry: chat.registry, base: base, componentStore: store, componentHost: f.service.host)
        if case .request = try turn.prepareLookup(model: f.model) {
            let ref = try #require(turn.offers.first { $0.op == "read_resource" })
            #expect(!turn.offers.contains { $0.op == "read_operation" })
            _ = try await turn.evaluate(#"{"requests":[{"op":"read_resource","handle":"\#(ref.handle)"}]}"#, latest: live)
        }
        let result = try turn.prepareLookup(model: f.model)
        if allowed == 0 {
            guard case .missingPrerequisite = result else { Issue.record("Unproved method branch"); return }
        } else {
            guard case .request(let plan) = result else { Issue.record("Missing verified choice"); return }
            let text = try plan.input.reviewableText()
            #expect(text.contains(decision) && !text.contains("Actually the quiet"))
            let op = try #require(turn.offers.first { $0.op == "read_operation" })
            func read(_ n: Int) -> String {
                #"{"requests":[{"op":"read_operation","handle":"\#(op.handle)","input":{"limit":\#(n)}}]}"#
            }
            var wrong = turn
            await #expect(throws: LookupFailure.self) { try await wrong.evaluate(read(allowed == 4 ? 8 : 4), latest: live) }
            #expect((await store.snapshot()).agentReceipts(claim.run.id).isEmpty)
            _ = try await turn.evaluate(read(allowed), latest: live)
        }
        #expect((await store.snapshot()).agentReceipts(claim.run.id).count == (allowed > 0 ? 1 : 0))
    }
}
