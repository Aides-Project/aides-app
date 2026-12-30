import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

/// The repeated text here is an assistant's claim, never a tool receipt.
struct DistinctReportEvidenceTests {
    @Test(arguments: [false, true])
    func sharedHeaderDoesNotEraseDifferentOutcomes(_ rolled: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        try await chat.reply("The canopy latch inspection uses HT27.", answer: "OK.")
        let header = "The canopy latch inspection uses SP34. "
        let wet = header + "The wet trial jammed the hinge."
        let dry = header + "The dry trial passed."
        let first = try await chat.reply("What happened in damp weather?", answer: wet)
        let second = try await chat.reply("What happened in sunshine?", answer: dry)
        let expected = [first.claim.run.id, second.claim.run.id]
        let question = "Compare both outcomes for the canopy latch inspection."
        var selection: TurnSelection?
        if rolled {
            for n in 1...6 {
                try await chat.reply("Sketch \(n)", answer: String(repeating: "Green grass. ", count: 360))
            }
            let ordinary = try await chat.reply(question, peer: true, answer: "Which two reports?")
            let body = try ordinary.plan.input.reviewableText()
            #expect(!body.contains(wet) && !body.contains(dry))
            #expect(ordinary.plan.verifiedIDs.isEmpty && ordinary.plan.dependencies.lookup.isEmpty)

            // The same words cannot retrieve old reports. The peer picks both
            // original replies from the signed results, in reverse order.
            let state = await f.service.store.snapshot()
            let draft = OptionsRequest(f.chat)
            let search = WorkspaceSearchRequest(workspace: try #require(state.workspaceID), draft: draft,
                                                query: "SP34", kind: .message)
            let hits = try await OperationGateway(registry: chat.registry).searchWorkspace(
                search, caller: .page(device: f.peer, draft: draft), in: state)
            let picks = try expected.reversed().map { id in
                try #require(hits.hits.first { $0.source.chat == f.chat.id && $0.source.id == id }?.source)
            }
            var choice = TurnSelection(revision: state.contextRevision ?? 0)
            choice.modelID = f.model.id
            choice.workspaceSources = picks
            selection = choice
        }
        let claim = try await chat.submit(question, peer: true, selection: selection)
        let plan = try await chat.plan(claim)
        let sent = plan.trace.sources.compactMap { $0.location.workspaceSource?.id }
            + plan.input.history.compactMap(\.sourceMessageID)
        #expect(sent.filter(expected.contains) == expected)
        let body = try plan.input.reviewableText()
        #expect(body.contains(wet) && body.contains(dry))
        #expect(plan.verifiedIDs == (rolled ? Set(expected) : []))
        #expect(plan.dependencies.lookup.isEmpty && plan.fittedReads == nil)
        let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
        var live = await f.service.store.snapshot()
        try policy.validate(live)
        if rolled {
            // Exclusion addresses the originating user turn, even when the
            // signed pick points to its assistant reply.
            try live.editMemory(.init(live.contextRevision ?? 0, .exclude(first.claim.origin, true)), device: f.owner)
            #expect(!live.includesOriginal(first.claim.origin, through: live.app.revision))
            #expect(throws: ApprovalExpired.self) { try policy.validate(live) }
        }
    }

    @Test(arguments: [false, true])
    func auditAndStatusQuestionsPreserveTheSameOriginalRepliesAndUpdate(_ audit: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let poll = "Did the harbor beacon respond?"
        let report = "The harbor beacon returned DK59."
        let first = try await chat.reply(poll, answer: report)
        let second = try await chat.reply(poll, answer: report)
        let update = try await chat.reply("I replaced the harbor beacon code with YM81.", answer: "Noted.")
        let question = audit ? "How many times did you report the old harbor beacon code? Quote each answer."
                             : "What is the latest harbor beacon code?"
        let result = try await chat.reply(question, peer: true)
        let replies = result.plan.input.history.filter { $0.role == .assistant && $0.text == report }
        #expect(replies.compactMap(\.sourceMessageID) == [first.claim.run.id, second.claim.run.id])
        #expect(result.plan.input.history.compactMap(\.sourceMessageID) == [
            first.claim.origin, first.claim.run.id, second.claim.origin, second.claim.run.id,
            update.claim.origin, update.claim.run.id
        ])
        #expect(result.plan.verifiedIDs.isEmpty && result.plan.fittedReads == nil)
    }

    @Test func aFreshUserConfirmationCanAgreeWithARepeatedOldAnswer() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let echo = "野餐集合点是竹亭。"
        let steps = ["我决定野餐集合点是竹亭。", "野餐集合点改为青瓦廊。", "野餐集合点又改为向阳坡。",
                     "我实地走过了，独立确认野餐集合点是竹亭。"]
        var ids = [UUID]()
        for step in steps {
            let turn = try await chat.reply(step, answer: echo)
            ids.append(turn.claim.origin)
        }
        let result = try await chat.reply("野餐集合点我先后定过哪些地方，实地核对后的决定是什么？", peer: true)
        let users = result.plan.input.history.filter { $0.role == .user }
        #expect(users.compactMap(\.sourceMessageID) == ids)
        #expect(users.map(\.text) == steps)
        #expect(result.plan.verifiedIDs.isEmpty)
    }
}
