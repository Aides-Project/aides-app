import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

extension AgentScaleTests {
    @Test(arguments: [
        ("For the quiet shift read 4 rows. For the live shift read 8 rows.", "Switch to the quiet shift.", 4),
        ("Do not infer a shift. Inspect 8 rows for the live shift and four rows for the quiet shift.", "Our final decision is the quiet shift.", 4),
        ("Read 4 records for quiet and 8 records for live.", "I choose the live shift.", 8),
        ("Read 8 records for quiet and 4 records for quiet.", "Use the quiet shift.", 0),
        ("Do not read 4 records for quiet and 8 records for live.", "Use the live shift.", 0),
        ("Read 8 rows for the live shift and 4 rows for the quiet shift.", "Use the quiet shift again if possible.", 0),
        ("静态班查四条，动态班查八条。", "更正，最后决定的是静态班。", 4),
        ("动态班取八条，静态班取四条。", "我们最终约定的是动态班。", 8),
        ("动态班取八条，静态班取四条。", "最后决定的是动态班的备选。", 0),
        ("Quiet: 4 rows. Live: 8 rows.", "Use the live shift after all.", 8),
        ("Inspect four rows for the quiet shift. Inspect eight rows for the live shift.", "Our choice is to use the quiet shift.", 4),
        ("For live use 8 rows. For quiet use 4 rows.", "Switch to the quiet shift.", 4),
        ("For live use 8 rows. For quiet use 4 rows.", "Switch to the quiet team.", 0),
        ("Quiet: 4 rows. Live: 8 rows.", "Use the quiet shift alternative.", 0),
        ("Quiet: 4 rows. Quiet shift: 8 rows.", "Use the quiet shift.", 8),
        ("Quiet: 4 rows. Live: 8 rows. If unsure read 9 rows.", "Use the quiet shift.", 0),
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
        try await verifyBranch(guide, decision: decision, allowed: allowed)
    }

    @Test(arguments: [
        ("For Catalog 0 use limit four. For other catalogs use limit eight.", 4),
        ("Inspect 4 rows for Catalog 0. Inspect 8 rows for other catalogs.", 4),
        ("Catalog 0: 4 rows. Other catalogs: 8 rows.", 4),
        ("Catalog 0 archive: 4 rows. Catalog 0 plans: 8 rows.", 0),
        ("For other catalogs inspect 8 rows. For Catalog 0 inspect 4 rows.", 4),
        ("Catalog 0: read the first four records. Other catalogs: read the first eight records.", 4),
        ("For Catalog 01 use limit four. For other catalogs use limit eight.", 0),
        ("For Catalog 0 Archive inspect 4 rows. For other catalogs inspect 8 rows.", 0),
        ("For Catalog 0 inspect 4 rows. For Catalog 0 inspect 8 rows.", 0)
    ])
    func namedMethodBranch(_ guide: String, _ allowed: Int) async throws {
        try await verifyBranch(guide, decision: nil, allowed: allowed)
    }

    @Test(arguments: [false, true])
    func choiceOnOptionalOffset(_ explicitZero: Bool) async throws {
        try await verifyBranch("For the quiet shift use limit 4. For the live shift use limit 8.",
                               decision: "Use the quiet shift.", allowed: 4, explicitZero: explicitZero)
    }

    private func verifyBranch(_ guide: String, decision: String?, allowed: Int, explicitZero: Bool? = nil) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await install(1, enabled: 1, perPackage: 1, on: f, guidance: guide, paged: true, offset: explicitZero != nil,
                          supplement: "Check the selected ledger.")
        let chat = ContinuityConversation(fixture: f)
        let store = f.service.store
        let chinese = guide.contains("条")
        if let decision {
            try await chat.reply(chinese ? "请选动态班。" : "Use the live shift.", answer: "OK.")
            try await chat.reply(decision, answer: "Actually the quiet shift means eight rows.")
        }
        let initial = await store.snapshot()
        var selected = TurnSelection(revision: initial.contextRevision ?? 0)
        selected.modelID = f.model.id
        selected.skill = try #require(initial.bindings?.first { $0.kind == .skill }?.id)
        let question = decision == nil ? "Use the Reading guide. Check Catalog 0." : chinese ? "请按前次约定的班和已选的方法查看 Catalog 0。" :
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
            if let decision { #expect(text.contains(decision) && !text.contains("Actually the quiet")) }
            let op = try #require(turn.offers.first { $0.op == "read_operation" })
            let offset = explicitZero == true ? #","offset":0"# : ""
            func read(_ n: Int) -> String {
                #"{"requests":[{"op":"read_operation","handle":"\#(op.handle)","input":{"limit":\#(n)\#(offset)}}]}"#
            }
            var wrong = turn
            await #expect(throws: LookupFailure.self) { try await wrong.evaluate(read(allowed == 4 ? 8 : 4), latest: live) }
            #expect((await store.snapshot()).agentReceipts(claim.run.id).isEmpty)
            var restored = try await TurnSession(pin, latest: live, work: claim.run, model: f.model,
                registry: chat.registry, base: base, recovering: true, componentStore: store, componentHost: f.service.host)
            _ = try await turn.evaluate(read(allowed), latest: live)
            if explicitZero == nil {
                // The chosen branch permits exactly one request in this
                // limit-only catalog. No model call may be spent repeating it.
                #expect(!turn.needsLookup)
                #expect(turn.completedPageCount == 1)
                #expect(turn.missingCount == 0)
                await #expect(throws: LookupFailure.self) {
                    try await turn.evaluate(#"{"action":"answer","text":"untrusted stop"}"#, latest: live)
                }
                let final = try turn.plan(.reply, model: f.model)
                #expect(try !final.input.reviewableText().contains("untrusted stop"))
            }
            let saved = try turn.evidence()
            try await restored.restore(saved, latest: { await store.snapshot() })
            if explicitZero == nil { #expect(!restored.needsLookup && restored.completedPageCount == 1) }
            #expect(try restored.evidence().checked(for: pin).operations.map(\.fingerprint) ==
                    saved.checked(for: pin).operations.map(\.fingerprint))
        }
        #expect((await store.snapshot()).agentReceipts(claim.run.id).count == (allowed > 0 ? 1 : 0))
    }
}

extension AgentScaleTests {
    @Test(arguments: [1, 2])
    func presentationNumbersOnAnotherAction(_ packages: Int) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let guide = "Display up to eight rows of matches. For handoff, select one entry."
        try await install(packages, enabled: packages, perPackage: 1, on: f, guidance: guide,
                          paged: true, supplement: "Verify the identifier.", firstIsGet: true)
        let chat = ContinuityConversation(fixture: f)
        let store = f.service.store
        let initial = await store.snapshot()
        var selected = TurnSelection(revision: initial.contextRevision ?? 0)
        selected.modelID = f.model.id
        selected.skill = try #require(initial.bindings?.first { $0.kind == .skill }?.id)
        let claim = try await chat.submit("Use the Reading guide. Check sample from Catalog 0.", peer: true, selection: selected)
        let state = await store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        var turn = try await TurnSession(pin, latest: live, work: claim.run, model: f.model,
            registry: chat.registry, base: base, componentStore: store, componentHost: f.service.host)
        guard case .request = try turn.prepareLookup(model: f.model) else { Issue.record("Blocked guide"); return }
        let ref = try #require(turn.offers.first { $0.op == "read_resource" })
        _ = try await turn.evaluate(#"{"requests":[{"op":"read_resource","handle":"\#(ref.handle)"}]}"#, latest: live)
        guard case .request = try turn.prepareLookup(model: f.model) else { Issue.record("Blocked record"); return }
        let op = try #require(turn.offers.first { $0.name.contains("Item 0000") })
        let result = try await turn.evaluate(#"{"requests":[{"op":"read_operation","handle":"\#(op.handle)","input":{"id":"sample"}}]}"#, latest: live)
        #expect(result.verified == 1 && result.missing == 0)
        let receipts = (await live()).agentReceipts(claim.run.id)
        #expect(receipts.count == 1)
        #expect(receipts.first?.1["preview"]?.text.contains("Display up to eight") == true)
    }
}

extension AgentScaleTests {
    // A sibling outside the user's target cannot create a new step.
    @Test(arguments: [
        (1, 5, "", true), (2, 5, "", true), (2, 1, "", true),
        (2, 0, "", false), (2, 5, " Then verify another record.", false)
    ])
    func scopedMethodStop(_ accounts: Int, _ total: Int, _ next: String, _ closed: Bool) async throws {
        try await scopedPage(accounts, total, next, closed, offset: false, filters: false)
    }

    // An optional page cursor does not make a verified, requested prefix
    // an open search. Filters and a second independent goal still matter.
    @Test(arguments: [("implicit", 5), ("zero", 5), ("zero", 1),
                      ("filterable", 5), ("open", 5), ("empty", 0)])
    func cursorOnScopedMethod(_ mode: String, _ total: Int) async throws {
        let open = mode == "open"
        try await scopedPage(2, total, open ? " Then check every remaining page." : "",
            mode == "implicit" || mode == "zero", offset: true, filters: mode == "filterable",
            explicitZero: mode != "implicit")
    }

    private func scopedPage(_ accounts: Int, _ total: Int, _ next: String, _ closed: Bool,
                            offset: Bool, filters: Bool, explicitZero: Bool = false) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await install(accounts, enabled: accounts, perPackage: 1, on: f,
                          guidance: "For the late run read 3 rows. For the early run read 5 rows.", paged: !offset || filters, offset: offset,
                          supplement: "Keep the selected order.")
        let chat = ContinuityConversation(fixture: f)
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        let (source, method) = try await store.update { state in
            let guide = try #require(state.bindings?.first { $0.kind == .skill })
            let binding = try #require(state.bindings?.first { $0.kind == .connector && $0.component == guide.component })
            let data = try #require(state.components.settings[binding.id]?["dataset"]?.uuid)
            state.components.datasets[data]?.records["rows"] = (0..<total).map { .object(["id": .string("tide-\($0)")]) }
            state.revise()
            return (binding.id, guide.id)
        }
        try await chat.reply("Use the late run.", answer: "I suggest the early run instead.")
        var choice = TurnSelection(revision: await live().contextRevision ?? 0)
        choice.skill = method
        choice.modelID = f.model.id
        let claim = try await chat.submit("Use the selected method for the agreed run. Check Catalog 0." + next,
                                         peer: true, selection: choice)
        let state = await live()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        var turn = try await TurnSession(pin, latest: live, work: claim.run, model: f.model,
             registry: chat.registry, base: base, componentStore: store, componentHost: f.service.host)
        _ = try turn.prepareLookup(model: f.model)
        let ref = try #require(turn.offers.first { $0.op == "read_resource" })
        #expect(!turn.offers.contains { $0.op == "read_operation" })
        _ = try await turn.evaluate(#"{"requests":[{"op":"read_resource","handle":"\#(ref.handle)"}]}"#, latest: live)
        _ = try turn.prepareLookup(model: f.model)
        let actions = turn.offers.filter { $0.op == "read_operation" }
        let offered = try #require(actions.first { $0.name.contains("Catalog 0") })
        #expect(actions.count == 1)
        let args = explicitZero ? #"{"limit":3,"offset":0}"# : #"{"limit":3}"#
        let batch = #"{"requests":[{"op":"read_operation","handle":"\#(offered.handle)","input":\#(args)}]}"#
        _ = try await turn.evaluate(batch, latest: live)
        let n = turn.completedPageCount
        print("SCOPED_STOP cursor=\(offset) zero=\(explicitZero) filterable=\(filters) actions=\(turn.catalog.operations.count) skills=\(turn.catalog.skills.count) accounts=\(accounts) rows=\(total) more=\(!next.isEmpty) complete=\(n != nil) verified=\(turn.verifiedCount) missing=\(turn.missingCount) next=\(turn.needsLookup)")
        #expect(n == (closed ? min(3, total) : nil))
        if total == 0 { #expect(turn.confirmedEmpty && turn.missingCount > 0) }
        if closed {
            #expect(!turn.needsLookup)
            let final = try turn.plan(.reply, model: f.model)
            #expect(try final.input.reviewableText().contains("tide-0"))
        }
        let evidence = try turn.evidence()
        var restored = try await TurnSession(pin, latest: live, work: claim.run, model: f.model,
            registry: chat.registry, base: base, recovering: true, componentStore: store, componentHost: f.service.host)
        var withdrawn = restored
        try await restored.restore(evidence, latest: live)
        #expect(restored.completedPageCount == n)
        var changed = await live()
        changed.components.settings[source] = nil
        await #expect(throws: (any Error).self) { try await withdrawn.restore(evidence, latest: fixedState(changed)) }
        let ops = turn.catalog.operations
        #expect(!ReadConditions("Do not use any method.", operations: ops).forbidden)
        #expect(!ReadConditions("不要用那个方法。", operations: ops).forbidden)
        try await f.sendFollowUp(to: claim, mode: .steer,
            accounts == 1 ? "请不要用 Catalog 0。" : "Do not use Catalog 0.")
        _ = try turn.syncSteering(in: await live())
        #expect(turn.completedPageCount == nil)
        let latest = try turn.plan(.reply, model: f.model)
        #expect(try !latest.input.reviewableText().contains("tide-0"))
        #expect((await live()).agentReceipts(claim.run.id).count == 1)
    }
}
