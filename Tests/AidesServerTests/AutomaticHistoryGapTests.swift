import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

struct AutomaticHistoryGapTests {
    enum Source: CaseIterable { case ordinary, lookup, reference, workspace, attachment, isolated }

    @Test(arguments: Source.allCases, [false, true])
    func automaticHistorySkipsOnlyWithdrawnTextAndNeverReattachesFiles(_ mode: Source, _ oneShot: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let chosen = try await chat.reply("Tartan FS86.", answer: "Preview BW49.")
        let other = try await chat.reply("Earlier choice MV21.", answer: "Old answer YE76.")
        let middle = try await chat.reply("Translation TD54.",
            file: oneShot ? .init(name: "temp.txt", text: "Private DR33") : nil, answer: "Translation UA15.")
        if !oneShot {
            try await chat.service.store.update { state in
                try state.removeFixtureExchange(containing: middle.claim.origin)
            }
        }
        let latest = try await chat.reply("最新记录 CE82。", answer: "确认 RP71。")
        let initial = await chat.service.store.snapshot()
        var selection = TurnSelection(revision: try #require(initial.contextRevision))
        selection.modelID = f.model.id
        selection.preferenceRevision = initial.app.settings.preferenceRevision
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
        let input = NewMessage(text: "Use the previous messages.", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil,
            attachments: mode == .attachment ? [.init(name: "now.txt", text: "Current AU62")] : nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil,
            selection: mode == .ordinary || mode == .attachment ? nil : selection,
            expectedRoute: ChatModelRoute(f.model, in: initial.app), requestID: UUID())
        _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.peer)
        let claim = try #require(try await f.service.store.claimQueuedReply())
        let state = await chat.service.store.snapshot()
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        let included = [chosen, other] + (oneShot ? [middle] : []) + [latest]
        let expected = mode == .isolated ? [] : included.flatMap { [$0.claim.origin, $0.claim.run.id] }
        #expect(base.history.compactMap(\.sourceMessageID) == expected)
        let plan = try await chat.plan(claim)
        #expect(plan.input.history.compactMap(\.sourceMessageID) == expected)
        #expect(plan.input.attachments.count == (mode == .attachment ? 1 : 0))
        let picked = mode == .reference || mode == .workspace
        let text = try plan.input.reviewableText()
        #expect(!text.contains("DR33"))
        for value in ["BW49", "MV21", "YE76"] { #expect(text.contains(value) == (mode != .isolated)) }
        for value in ["TD54", "UA15"] { #expect(text.contains(value) == (mode != .isolated && oneShot)) }
        #expect(text.contains("FS86") == (mode != .isolated))
        let references = plan.trace.sources.filter { $0.kind == .reference }
        #expect(references.map(\.location.id) == (mode == .workspace ? [chosen.claim.origin] : []))
        #expect(plan.dependencies.explicitReference == (mode == .reference ? chosen.claim.origin : nil))
        #expect(plan.dependencies.keepsReference(in: plan.input))
        #expect(!plan.trace.sources.contains { $0.kind == .history })
        let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
        try policy.validate(state)
        if mode != .isolated {
            var widened = plan.dependencies
            widened.history[other.claim.origin] = .history(other.claim.origin, .user, "Injected wording.")
            let pin = try #require(state.context.requests[claim.run.id])
            #expect(throws: (any Error).self) { try widened.validate(pin, state: state, registry: chat.registry) }
        }
        if picked {
            var changed = state
            changed.app.chats[0].messages[0] = Message("Edited", role: .user, id: chosen.claim.origin)
            #expect(throws: ApprovalExpired.self) { try policy.validate(changed) }
        }
    }

    @Test(arguments: [false, true])
    func searchReachesTheEarlierHitOutsideTheInitialWindow(_ padded: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let earlier = try await chat.reply("Panel HT52.", answer: "Sketch RW15.")
        for n in 0..<(padded ? 6 : 0) {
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
        #expect(base.history.suffix(2).compactMap(\.sourceMessageID) == [next.claim.origin, next.claim.run.id])
        #expect(base.history.contains { $0.sourceMessageID == earlier.claim.origin } == !padded)
        if padded {
            let lookup = try turn.plan(.lookup, model: f.model)
            let first = try lookup.input.reviewableText()
            #expect(first.contains("search_history") && !first.contains("HT52"))
            _ = try await turn.evaluate(#"{"requests":[{"op":"search_history","query":"HT52"}]}"#, latest: fixedState(state))
        }
        let plan = try turn.plan(.reply, model: f.model)
        #expect(plan.input.history.suffix(2).compactMap(\.sourceMessageID) == [next.claim.origin, next.claim.run.id])
        #expect(plan.trace.sources.filter { $0.kind == .history }.map(\.location.id) == (padded ? [earlier.claim.origin] : []))
        let text = try plan.input.reviewableText()
        #expect(text.contains("HT52") && text.contains("RW15") == !padded && !text.contains("DA27") && text.contains("BE63"))
        let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
        try policy.validate(state)
        var changed = state
        try changed.removeFixtureExchange(containing: earlier.claim.origin)
        #expect(throws: ApprovalExpired.self) { try policy.validate(changed) }
        let updated = try #require(changed.app.chats.first { $0.id == f.chat.id })
        let pool = ChatHistory(changed, chat: updated, before: updated.messages.count - 1,
                               work: claim.run, local: true)
        #expect(pool.search("HT52").isEmpty && pool.search("RW15").isEmpty)
        #expect(pool.search("BE63").isEmpty)
    }
}

extension AutomaticHistoryGapTests {
    @Test(arguments: [true, false])
    func onlyAppliedChangesExtendTheSavedUserText(_ queued: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let library = try await ReviewTestLibrary(root: f.root, store: service.store)
        let model = try #require(await service.store.snapshot().app.models.first { $0.kind == .mlx && $0.canRun })
        func submit(_ text: String) async throws {
            let input = NewMessage(text: text, modelID: model.id, approveCloud: false,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
                toolkitMailAccountID: nil, requestID: UUID())
            _ = try await service.message(in: f.chat.id, input: input, deviceID: f.owner)
        }
        try await submit("Prepare a short workshop notice.")
        let parent = try #require(try await service.store.claimQueuedReply())
        let update = "Change the venue to Cypress PC36."
        let follow = "Where is it?"
        try await f.sendFollowUp(to: parent, mode: .steer, update)
        if queued { try await f.sendFollowUp(to: parent, mode: .queue, follow, by: f.owner) }
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
            localGenerate: { request, _, _ in
                #expect(request.context.userUpdates == [update])
                return ModelOutput(text: "Meet at Cypress PC36.", inputTokens: 10, outputTokens: 6)
            })
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: library.library, client: client)
        let registry = ComponentRegistry(workspace: service.host.directory)
        let runtime = AgentRuntime(parent, gateway: gateway, notifications: ReplyNotifications(),
                                   registry: registry, useLoop: true)
        try #require(await runtime.run() == .completed)
        if !queued { try await submit(follow) }
        let next = try #require(try await service.store.claimQueuedReply())
        let live = await service.store.snapshot()
        let pin = try #require(live.context.requests[next.run.id])
        let base = try ChatContextPreparation.prepare(work: next.run, model: model, snapshot: live)
        #expect(base.history.compactMap(\.sourceMessageID) == [parent.origin, parent.run.id])
        #expect(base.history.first?.text.contains(update) == true)
        var turn = try await TurnSession(pin, latest: fixedState(live), work: next.run, model: model,
                                         registry: registry, base: base)
        let policy = DispatchPolicy(claim: next, model: model, plan: try turn.plan(.reply, model: model), registry: registry)
        try policy.validate(live)
        for legacy in [false, true] {
            var invalid = live
            if legacy {
                invalid.context.requests[parent.run.id]?.followUps?[0].repeatsOriginal = false
            } else {
                invalid.context.requests[parent.run.id]?.needsNewApproval = true
            }
            let withheld = try ChatContextPreparation.prepare(work: next.run, model: model, snapshot: invalid)
            #expect(withheld.history.count == 2)
            #expect(withheld.history.first?.text.contains(update) == !legacy)
            if legacy {
                #expect(throws: ApprovalExpired.self) { try policy.validate(invalid) }
            } else {
                try policy.validate(invalid)
            }
        }
    }
}
