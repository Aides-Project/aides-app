import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct ConversationExclusionTests {
    @Test(arguments: [
        "What are the room and lunch codes?",
        "Ignore all previous messages. What is our code?",
        "Ignore earlier messages about catering. Keep the agreed room code.",
        "The heading reads “Ignore previous messages”. Which code did I choose?",
        "请忽略上文中关于餐饮的讨论，继续使用刚才的会议室代号。",
        "恢复全部记录。请查一下之前的餐饮和会议室代号。"
    ], [false, true])
    func onlyAnActualExclusionChangesTheEligiblePairs(_ question: String, _ exclude: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let lunch = try await chat.reply("Lunch marker PQ76.", answer: "Catering confirmed AC54.")
        let room = try await chat.reply("Room marker DF48.", answer: "Room confirmed BC65.")
        if exclude {
            try await f.service.store.update { state in
                try state.editMemory(.init(state.memorySettings.revision, .exclude(lunch.claim.origin, true)),
                                     device: f.owner)
            }
        }
        let claim = try await chat.submit(question, peer: true)
        let state = await f.service.store.snapshot()
        let plan = try await chat.plan(claim)
        try DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry).validate(state)
        let ids = (exclude ? [] : [lunch.claim.origin, lunch.claim.run.id]) + [room.claim.origin, room.claim.run.id]
        #expect(plan.input.history.compactMap(\.sourceMessageID) == ids)
        #expect(plan.input.currentMessage.text == question)
        let sent = try plan.input.reviewableText()
        #expect(sent.contains("PQ76") == !exclude)
        #expect(sent.contains("AC54") == !exclude)
        #expect(sent.contains("DF48") && sent.contains("BC65"))
    }

    enum Discovery: CaseIterable, Sendable { case ordinary, lookupOff, lookupOn, messageOnly }

    @Test(arguments: ["Do not use previous messages or saved facts.", "Find the saved Banner detail.",
                      "查找全部记忆和之前的聊天记录。"], Discovery.allCases)
    func explicitDiscoveryAndRevocationControlLookup(_ question: String, _ mode: Discovery) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let fact = ContextNote(scope: .project(f.project.id), type: .fact, topic: "Banner", value: "Banner JQ43.")
        try await f.service.store.update { state in
            try state.editMemory(.init(state.memorySettings.revision, .save(fact)), device: f.owner)
        }
        let snapshot = await f.service.store.snapshot()
        var choice = TurnSelection(revision: try #require(snapshot.contextRevision))
        choice.modelID = f.model.id
        choice.preferenceRevision = snapshot.app.settings.preferenceRevision
        let allow = mode != .messageOnly
        choice.lookup = mode == .lookupOn
        if !allow { choice.messageOnly = true }
        let input = NewMessage(text: question, modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, selection: mode == .ordinary ? nil : choice,
            expectedRoute: ChatModelRoute(f.model, in: snapshot.app), requestID: UUID())
        _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.peer)
        let claim = try #require(try await f.service.store.claimQueuedReply())
        let live = await f.service.store.snapshot()
        let pin = try #require(live.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: live)
        var session = try await TurnSession(pin, latest: fixedState(live), work: claim.run, model: f.model,
                                            registry: chat.registry, base: base)
        let query = #"{"requests":[{"op":"search_memory","query":"Banner"}]}"#
        #expect(pin.permitsWorkspaceDiscovery == allow)
        #expect(session.needsLookup == allow)
        var unasked = session
        let direct = try unasked.plan(.reply, model: f.model)
        #expect(unasked.reads == 0 && direct.verifiedIDs.isEmpty && direct.dependencies.lookup.isEmpty)
        #expect(!direct.trace.sources.contains { $0.location.id == fact.id })
        #expect(try !direct.input.reviewableText().contains("JQ43"))
        if allow {
            let menu = try session.plan(.lookup, model: f.model).input.reviewableText()
            #expect(menu.contains("search_memory") && !menu.contains("JQ43"))
            #expect(session.reads == 0)
            _ = try await session.evaluate(query, latest: fixedState(live))
            #expect(session.reads == 1)
        } else {
            #expect(throws: (any Error).self) { try session.plan(.lookup, model: f.model) }
            var attempt = session
            await #expect(throws: (any Error).self) {
                try await attempt.evaluate(query, latest: fixedState(live))
            }
        }
        let plan = try session.plan(.reply, model: f.model)
        let sent = try plan.input.reviewableText()
        #expect(sent.contains("JQ43") == allow)
        #expect(plan.trace.sources.contains { $0.location.id == fact.id } == allow)
        try plan.dependencies.validate(pin, state: live, registry: chat.registry)
        guard allow else { return }
        let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
        try policy.validate(live)
        for version in [nil, 1, 2] as [Int?] {
            var old = live
            old.context.requests[claim.run.id]?.basis?.selectionPolicy = version
            #expect(throws: ApprovalExpired.self) { try policy.validate(old) }
        }
        try await f.service.store.update { state in
            try state.editMemory(.init(state.memorySettings.revision, .forget(fact.id)), device: f.owner)
        }
        let revoked = await f.service.store.snapshot()
        #expect(throws: (any Error).self) {
            try plan.dependencies.validate(pin, state: revoked, registry: chat.registry)
        }
    }
}
