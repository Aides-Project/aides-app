import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

struct AutomaticHistoryGapTests {
    enum Source: CaseIterable { case ordinary, lookup, reference, workspace, attachment, isolated }

    @Test(arguments: Source.allCases, [false, true])
    func aSelectionNeverWidensTheAutomaticSuffix(_ mode: Source, _ oneShot: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let chosen = try await chat.reply("Tartan FS86.", answer: "Preview BW49.")
        let other = try await chat.reply("Earlier choice MV21.", answer: "Old answer YE76.")
        let middle = try await chat.reply("Translation TD54.",
            file: oneShot ? .init(name: "temp.txt", text: "Private DR33") : nil, answer: "Translation UA15.")
        if !oneShot {
            try await chat.service.store.update { state in
                try state.editMemory(.init(state.memorySettings.revision, .exclude(middle.claim.origin, true)), device: f.owner)
            }
        }
        let latest = try await chat.reply("最新记录 CE82。", answer: "确认 RP71。")
        let initial = await chat.service.store.snapshot()
        var selection = TurnSelection(revision: try #require(initial.contextRevision))
        selection.modelID = f.model.id
        selection.lookup = mode == .lookup
        if mode == .reference { selection.reference = chosen.claim.origin }
        if mode == .isolated { selection.messageOnly = true }
        if mode == .workspace {
            let draft = OptionsRequest(f.chat)
            let search = WorkspaceSearchRequest(workspace: try #require(initial.workspaceID),
                                                draft: draft, query: "Tartan", kind: .message)
            let hits = try await OperationGateway(registry: chat.registry).searchWorkspace(
                search, caller: .page(device: f.peer, draft: draft), in: initial)
            selection.workspaceSources = [try #require(hits.hits.first { $0.source.id == chosen.claim.origin }?.source)]
        }
        let claim = try await chat.submit("Use the previous messages.", peer: true,
            selection: mode == .ordinary || mode == .attachment ? nil : selection,
            file: mode == .attachment ? .init(name: "now.txt", text: "Current AU62") : nil)
        let state = await chat.service.store.snapshot()
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        let expected = mode == .isolated ? [] : [latest.claim.origin, latest.claim.run.id]
        #expect(base.history.compactMap(\.sourceMessageID) == expected)
        let plan = try await chat.plan(claim)
        #expect(plan.input.history.compactMap(\.sourceMessageID) == expected)
        #expect(plan.input.attachments.count == (mode == .attachment ? 1 : 0))
        let picked = mode == .reference || mode == .workspace
        let text = try plan.input.reviewableText()
        #expect(!["BW49", "MV21", "YE76", "TD54", "DR33", "UA15"].contains { text.contains($0) })
        #expect(text.components(separatedBy: "FS86").count == (picked ? 2 : 1))
        let references = plan.trace.sources.filter { $0.kind == .reference }
        #expect(references.map(\.location.id) == (picked ? [chosen.claim.origin] : []))
        #expect(!plan.trace.sources.contains { $0.kind == .history })
        let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
        try policy.validate(state)
        if mode != .isolated {
            var widened = plan.dependencies
            widened.history[other.claim.origin] = .history(other.claim.origin, .user, "Earlier choice MV21.")
            let pin = try #require(state.context.requests[claim.run.id])
            #expect(throws: (any Error).self) { try widened.validate(pin, state: state, registry: chat.registry) }
        }
        if picked {
            var changed = state
            changed.app.chats[0].messages[0] = Message("Edited", role: .user, id: chosen.claim.origin)
            #expect(throws: ApprovalExpired.self) { try policy.validate(changed) }
        }
    }

    @Test func onlyTheExplicitLiteralSearchCanReachTheEarlierHit() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let earlier = try await chat.reply("Panel HT52.", answer: "Sketch RW15.")
        for n in 1...6 {
            try await chat.reply("Draft \(n)", answer: String(repeating: "Ink ", count: 1300))
        }
        try await chat.reply("Translate.", file: .init(name: "once.txt", text: "Private DA27"), answer: "Hidden BE63.")
        let next = try await chat.reply("Latest stage.", answer: "Ready.")
        var choice = TurnSelection(revision: await chat.service.store.snapshot().contextRevision ?? 0)
        choice.modelID = f.model.id
        choice.lookup = true
        let claim = try await chat.submit("Review the panel.", peer: true, selection: choice)
        let state = await chat.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        var turn = try await TurnSession(pin, latest: fixedState(state), work: claim.run, model: f.model,
                                         registry: chat.registry, base: base)
        #expect(base.history.compactMap(\.sourceMessageID) == [next.claim.origin, next.claim.run.id])
        _ = try turn.plan(.lookup, model: f.model)
        _ = try await turn.evaluate(#"{"requests":[{"op":"search_history","query":"HT52"}]}"#, latest: fixedState(state))
        let plan = try turn.plan(.reply, model: f.model)
        #expect(plan.input.history.compactMap(\.sourceMessageID) == [next.claim.origin, next.claim.run.id])
        #expect(plan.trace.sources.filter { $0.kind == .history }.map(\.location.id) == [earlier.claim.origin])
        let text = try plan.input.reviewableText()
        #expect(text.contains("HT52") && !text.contains("RW15") && !text.contains("DA27") && !text.contains("BE63"))
        let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
        try policy.validate(state)
        var changed = state
        try changed.editMemory(.init(changed.memorySettings.revision, .exclude(earlier.claim.origin, true)), device: f.owner)
        #expect(throws: ApprovalExpired.self) { try policy.validate(changed) }
    }
}
