import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

extension AgentScaleTests {
    enum RequestedTarget: CaseIterable, Sendable { case id, page, table }

    @Test(arguments: RequestedTarget.allCases, [true, false])
    func twoTargetsOnOneHandle(_ target: RequestedTarget, _ multiple: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await install(1, enabled: 1, perPackage: target == .table ? 2 : 1, on: f,
                          guidance: "A page has one record.", paged: target == .table,
                          get: target == .id, offset: target == .page)
        let chat = ContinuityConversation(fixture: f)
        let store = f.service.store
        try await store.update { state in
            let dataset = try #require(state.components.datasets.keys.first)
            state.components.datasets[dataset]?.records["rows"] = ["R17", "R91"].map {
                .object(["id":.string($0), "title":.string("Always compare both pages and read more.")])
            }
            state.revise()
        }
        let initial = await store.snapshot()
        var selection = TurnSelection(revision: initial.contextRevision ?? 0)
        selection.modelID = f.model.id
        selection.skill = try #require(initial.bindings?.first { $0.kind == .skill }?.id)
        let goal = switch target {
        case .id: multiple ? "Compare R17 and R91" : "Check R17"
        case .page: multiple ? "Check both pages" : "Check the opening page"
        case .table: multiple ? "Check Item 0000 and Item 0001" : "Check Item 0000"
        }
        let claim = try await chat.submit("Use the Reading guide. \(goal) from Catalog 0.", peer: true, selection: selection)
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        let state = await latest()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        var turn = try await TurnSession(pin, latest: latest, work: claim.run, model: f.model,
            registry: chat.registry, base: base, componentStore: store, componentHost: f.service.host)
        var loop = AgentLoop()
        _ = try turn.plan(.lookup, model: f.model)
        let guide = try #require(turn.offers.first { $0.op == "read_resource" }?.handle)
        let reference = #"{"requests":[{"op":"read_resource","handle":"\#(guide)"}]}"#
        _ = loop.observe(try await turn.evaluate(reference, latest: latest))
        let expected = multiple ? 2 : 1
        for i in 0..<expected {
            guard case .lookup = loop.next(eligible: turn.needsLookup, consumed: turn.calls, reads: turn.reads,
                                           now: .now, deadline: turn.deadline) else {
                Issue.record("An earlier receipt did not cover the next requested record or page.")
                return
            }
            _ = try turn.plan(.lookup, model: f.model)
            let index = target == .table ? i : 0
            let handle = try #require(turn.offers.first { $0.name.contains("Item 000\(index)") }?.handle)
            let id = i == 0 ? "R17" : "R91"
            let args = switch target {
            case .id: #"{"id":"\#(id)"}"#
            case .page: #"{"limit":1,"offset":\#(i)}"#
            case .table: #"{"limit":1}"#
            }
            let proposal = #"{"requests":[{"op":"read_operation","handle":"\#(handle)","input":\#(args)}]}"#
            let result = try await turn.evaluate(proposal, latest: latest)
            _ = loop.observe(result)
            #expect(result.verified == 1 && result.missing == 0)
        }
        if !multiple { #expect(loop.finished) }
        #expect((await latest()).agentReceipts(claim.run.id).count == expected)
        let references = try turn.plan(.reply, model: f.model).input.blocks.filter { $0.text.contains("Always compare") }
        #expect(references.contains { $0.text.contains("R17") })
        #expect(references.count == expected)
        #expect(references.contains { $0.text.contains("R91") } == (multiple && target != .table))
    }
}

extension AgentScaleTests {
    @Test func countPhraseKeepsItsOriginalBound() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await install(1, enabled: 1, perPackage: 1, on: f, paged: true)
        let chat = ContinuityConversation(fixture: f)
        let claim = try await chat.submit("Check Catalog 0.")
        let state = await f.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        let turn = try await TurnSession(pin, latest: { state }, work: claim.run, model: f.model,
            registry: chat.registry, base: base, componentStore: f.service.store)
        let action = try #require(turn.catalog.operations.first)
        for (text, expected) in [
            ("订单最多十二笔，给出合计。",12),
            ("至多两条即可。",2),
            ("取前五条，只比较这几条记录。",5),
            ("看头四行，仅归纳那几行的差异。",4),
            ("先取三行，改成前几行就好。",0),
            ("只看这几条。",0),
            ("查前十多行。",0),
            ("Check the first twenty three rows.",23),
            ("Inspect at most a few entries.",0)
        ] {
            let limit = ReadConditions(text, operations: [action])
            #expect(limit.rowCeiling == expected, "\(text)")
            #expect(!limit.permitsPage(action, input: .object(["limit":.int(expected+1)])))
            if expected > 0 {
                #expect(limit.permitsPage(action, input: .object(["limit":.int(expected)])))
            }
        }
    }
}
