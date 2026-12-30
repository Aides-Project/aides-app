import AidesCore
import AidesExecution
@testable import AidesServer
import Foundation
import Testing
import struct Vapor.Abort

/// Exercise the ordinary local, paired admission path without a v13 grant.
/// An unresolved single-answer scope must never silently become the normal tail.
struct PreviousAnswerBoundaryTests {
    enum Variation: CaseIterable, Sendable { case single, earlier, excluded, forgotten }

    @Test(arguments: [
        "只许读取上一条助手原文。", "Only read your previous answer.",
        "只要你上轮给的代号。不要看前文。", "Read only the name from your previous answer.",
        "只要你上轮给的代号。只允许读取上一条助手原文。"
    ])
    func aReadLimitIsNeverAFieldRequest(_ question: String) async throws {
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let chat = ContinuityConversation(fixture: fixture)
        _ = try await chat.reply("Give me a name.", answer: "Coral")
        let limits = RecallDirections(question)
        #expect(!limits.asksForPreviousField(question))
        let before = await chat.service.store.snapshot()
        await #expect(throws: (any Error).self) { _ = try await chat.submit(question, peer: true) }
        let after = await chat.service.store.snapshot()
        #expect(before.runs.map(\.id) == after.runs.map(\.id))
    }

    @Test func aReopenedTaskStillNamesExactlyTheApprovedPredecessor() async throws {
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let chat = ContinuityConversation(fixture: fixture)
        _ = try await chat.reply("Choose a name for the bridge.", answer: "Far Shore")
        let prior = try await chat.reply("Suggest a name for the mural.", answer: "Zia")
        let question = "Just the name from your previous answer."
        let request = NewMessage(text: question, modelID: fixture.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: nil)
        _ = try await chat.service.message(in: fixture.chat.id, input: request, deviceID: fixture.peer)
        let reopened = try await AidesService(host: fixture.service.host)
        let claim = try #require(try await reopened.store.claimQueuedReply())
        let live = await reopened.store.snapshot()
        let input = try ChatContextPreparation.prepare(work: claim.run, model: fixture.model, snapshot: live)
        #expect(input.history.compactMap(\.sourceMessageID) == [prior.claim.origin, prior.claim.run.id])
        let pin = try #require(live.context.requests[claim.run.id])
        var session = try await TurnSession(pin, latest: fixedState(live), work: claim.run, model: fixture.model,
                                            registry: chat.registry, base: input)
        let plan = try session.plan(.reply, model: fixture.model)
        let policy = DispatchPolicy(claim: claim, model: fixture.model, plan: plan, registry: chat.registry)
        try policy.validate(live)
        try await reopened.store.update { state in
            try state.editMemory(.init(state.memorySettings.revision, .exclude(prior.claim.origin, true)), device: fixture.owner)
            try state.editMemory(.init(state.memorySettings.revision, .exclude(prior.claim.origin, false)), device: fixture.owner)
        }
        let changed = await reopened.store.snapshot()
        #expect(throws: (any Error).self) { try policy.validate(changed) }
        #expect(throws: (any Error).self) {
            try ChatContextPreparation.prepare(work: claim.run, model: fixture.model, snapshot: changed)
        }
    }

    @Test(arguments: Variation.allCases, [false,true])
    func anUnresolvedPreviousAnswerCannotFallBackToEarlierPairs(_ variation: Variation, english: Bool) async throws {
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let chat = ContinuityConversation(fixture: fixture)
        if variation != .single {
            _ = try await chat.reply("Other name XY319.", answer: "Unrelated answer BV227.")
        }
        let prior = try await chat.reply(english ? "Suggest a name for the mural." : "给徒步队起个代号。",
                                         answer: english ? "Zia." : "我建议叫澄江。")
        if variation == .excluded || variation == .forgotten {
            try await chat.service.store.update { state in
                let revision = state.memorySettings.revision
                if variation == .excluded {
                    try state.editMemory(.init(revision, .exclude(prior.claim.origin, true)), device: fixture.owner)
                } else {
                    let note = ContextNote(scope: .chat(fixture.chat.id), value: "Fixture name.",
                                           source: prior.claim.run.id)
                    try state.editMemory(.init(revision, .save(note)), device: fixture.owner)
                    try state.editMemory(.init(state.memorySettings.revision, .forget(note.id)), device: fixture.owner)
                    try #require(state.context.notes[note.id] == nil)
                    try #require(state.context.forgotten[prior.claim.origin] == true)
                }
            }
        }
        let ask = english ? "Just the name from your previous answer." : "只要你上轮给的代号。"
        if variation == .single || variation == .earlier {
            let claim = try await chat.submit(ask, peer: true)
            let plan = try await chat.plan(claim)
            let approved = await chat.service.store.snapshot()
            let pin = try #require(approved.context.requests[claim.run.id])
            #expect(pin.basis?.adjacentReplyDigest != nil)
            #expect(pin.basis?.workspaceRead == nil && pin.basis?.notes.isEmpty == true)
            #expect(plan.input.history.compactMap(\.sourceMessageID) == [prior.claim.origin, prior.claim.run.id])
            let input = try plan.input.reviewableText()
            #expect(!input.contains("XY319") && !input.contains("BV227"))
            let policy = DispatchPolicy(claim: claim, model: fixture.model, plan: plan, registry: chat.registry)
            #expect(plan.input.preference == nil)
            #expect(plan.input.excerpts.isEmpty && plan.input.attachments.isEmpty && plan.input.userUpdates.isEmpty)
            let device = try #require(pin.deviceTurn)
            let block = ContextBlock(.progress, citation: DeviceTurn.citation, label: "Device scope",
                                     text: device.modelFacts(available: false))
            #expect(plan.input.blocks == [block])
            #expect(plan.trace.sources.isEmpty)
            try policy.validate(approved)
            let replacements: [[ContextBlock]] = [
                [], [block, block],
                [.init(.progress, citation: block.citation, label: block.label, text: block.text + " extra")],
                [.init(.progress, citation: block.citation, label: "Other", text: block.text)],
                [.init(.progress, citation: "D2", label: block.label, text: block.text)],
                [.init(.history, citation: block.citation, label: block.label, text: block.text)]
            ]
            for blocks in replacements {
                let input = plan.input.including(blocks, localOnly: plan.input.localOnly, removalOrder: [])
                let modified = ContextPlan(purpose: .reply, input: input, trace: plan.trace, dependencies: plan.dependencies)
                let invalid = DispatchPolicy(claim: claim, model: fixture.model, plan: modified, registry: chat.registry)
                #expect(throws: (any Error).self) { try invalid.validate(approved) }
            }
            // Same pin and dependencies, different bytes, order, or an
            // incomplete pair. Authority is checked against the final frame.
            let pair = plan.input.history
            try #require(pair.count == 2)
            let injected = ModelMessage(role: .assistant, text: "Different", sourceMessageID: prior.claim.run.id)
            let sameText = ModelMessage(role: .assistant, text: pair[1].text, sourceMessageID: UUID())
            for represented in [[pair[0], injected], [pair[0], sameText], [pair[1], pair[0]], [pair[1]], [injected] + pair] {
                let input = ModelContext(applicationInstructions: plan.input.applicationInstructions,
                    history: represented, currentMessage: plan.input.currentMessage)
                    .including(plan.input.blocks, localOnly: plan.input.localOnly, removalOrder: [])
                let modified = ContextPlan(purpose: .reply, input: input, trace: plan.trace, dependencies: plan.dependencies)
                let invalid = DispatchPolicy(claim: claim, model: fixture.model, plan: modified, registry: chat.registry)
                #expect(throws: (any Error).self) { try invalid.validate(approved) }
            }
            var replay = approved
            let position = try #require(replay.app.chats[0].messages.firstIndex(where: { $0.id == prior.claim.run.id }))
            replay.app.chats[0].messages[position] = Message("Replacement", role: .assistant, id: prior.claim.run.id)
            #expect(throws: (any Error).self) { try policy.validate(replay) }
            var old = pin
            old.basis?.adjacentReplyDigest = nil
            #expect(throws: (any Error).self) { try old.validateRecall(of: ask, state: approved) }
            try await chat.service.store.update { state in
                try state.editMemory(.init(state.memorySettings.revision, .exclude(prior.claim.origin, true)), device: fixture.owner)
            }
            let after = await chat.service.store.snapshot()
            #expect(throws: (any Error).self) { try policy.validate(after) }
            #expect(throws: (any Error).self) {
                try ChatContextPreparation.prepare(work: claim.run, model: fixture.model, snapshot: after)
            }
            return
        }
        let before = await chat.service.store.snapshot()
        #expect(RecallDirections(ask).dialogueRange == .needsReview)
        do {
            _ = try await chat.submit(ask, peer: true)
            Issue.record("Unresolved range was accepted")
        } catch let error as Abort {
            #expect(error.status == .badRequest)
            #expect(error.reason == "Review the exact turns to use, or use only this message.")
        }
        let after = await chat.service.store.snapshot()
        #expect(before.app.chats.first?.messages == after.app.chats.first?.messages)
        #expect(before.runs.map(\.id) == after.runs.map(\.id))
    }
}
