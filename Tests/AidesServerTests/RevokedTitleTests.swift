import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct RevokedTitleTests {
    private let marker = "RavenIcicle"
    private let destination = Chat(title: "Other project", role: .task)

    private func localGateway(_ service: AidesService) -> ModelGateway {
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
                                 exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
        return ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                            localModels: service.localModels, client: client)
    }

    private func createTitledOpening(_ f: OperationFixture) async throws -> ClaimedReply {
        let chat = ContinuityConversation(fixture: f)
        try await f.service.store.update { state in
            state.app.chats = [
                Chat(title: "New Chat", role: .task, projectID: f.project.id, areaID: f.chat.areaID,
                     id: f.chat.id, awaitsAutomaticTitle: true), destination
            ]
            state.revise()
        }
        let first = try await chat.reply("\(marker) for the winter market.", answer: "Noted.")
        let titles = ReplyFollowUp(gateway: localGateway(f.service), registry: chat.registry)
        await titles.schedule(first.claim)
        for _ in 0..<200 {
            if await f.service.store.snapshot().app.chats[0].awaitsAutomaticTitle != true { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await titles.stop()
        let state = await f.service.store.snapshot()
        try #require(state.app.chats[0].title.contains(marker))
        try #require(state.context.calls.values.contains {
            $0.purpose == .title && $0.taskID == first.claim.run.id && $0.receivedAt != nil
        })
        return first.claim
    }

    private static func forgetNote(from message: UUID, chat: UUID, device: UUID, in state: inout ServerState) throws {
        let original = try #require(state.app.chats.first { $0.id == chat }?.messages.first { $0.id == message })
        let note = ContextNote(scope: .chat(chat), value: original.text, source: message)
        try state.editMemory(.init(state.memorySettings.revision, .save(note)), device: device)
        try #require(state.context.notes[note.id]?.source == message)
        try state.editMemory(.init(state.memorySettings.revision, .forget(note.id)), device: device)
        #expect(state.context.notes[note.id] == nil)
    }

    enum Scope: CaseIterable, Sendable { case ordinary, explicit, messageOnly }

    @Test(arguments: ["visible", "forgetReply", "forget", "rename", "independent"], Scope.allCases)
    func lookupOfLaterMessageAfterRestart(_ mode: String, scope: Scope) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let opening = try await createTitledOpening(f)
        try await f.service.store.update { state in
            if mode == "rename" {
                // Model a manual replacement, as in CloudProjectionBoundaryTests.
                var replacement = Chat(title: "My own notebook", role: .task, projectID: f.project.id,
                                       areaID: f.chat.areaID, id: f.chat.id)
                replacement.messages = state.app.chats[0].messages
                replacement.modelID = state.app.chats[0].modelID
                state.app.chats[0] = replacement
            }
            if mode != "visible" {
                let source = mode == "forgetReply" ? opening.run.id : opening.origin
                try Self.forgetNote(from: source, chat: f.chat.id, device: f.peer, in: &state)
            }
        }
        let text = "Glassfin opens at noon." + (mode == "independent" ? " New name: \(marker)." : "")
        let second = try await ContinuityConversation(fixture: f).reply(text, answer: "OK.")
        let service = try await AidesService(host: f.service.host)
        let registry = ComponentRegistry(workspace: service.host.directory)
        let gateway = OperationGateway(registry: registry)
        let draft = OptionsRequest(destination)
        let page = WorkspaceCaller.page(device: f.peer, draft: draft)
        let snapshot = await service.store.snapshot()
        let saved = try #require(snapshot.app.chats.first { $0.id == f.chat.id })
        #expect(saved.messages.first { $0.id == opening.origin }?.text == "\(marker) for the winter market.")
        #expect(saved.messages.first { $0.id == opening.run.id }?.text == "Noted.")
        if mode == "rename" { #expect(saved.title == "My own notebook") }
        else { #expect(saved.title.contains(marker)) }
        let search = WorkspaceSearchRequest(workspace: try #require(snapshot.workspaceID), draft: draft,
                                            query: "Glassfin", kind: .message)
        let hits = try await gateway.searchWorkspace(search, caller: page, in: snapshot)
        let hit = try #require(hits.hits.first { $0.source.id == second.claim.origin })
        #expect(hit.title == (mode == "visible" ? saved.title : "Chat"))
        #expect(hit.excerpt == text)
        #expect(try await gateway.readWorkspace(hit.source, caller: page, in: snapshot) == text)

        let route = try #require(ChatModelRoute(f.model, in: snapshot.app))
        var selection = TurnSelection(revision: try #require(snapshot.contextRevision))
        selection.modelID = route.modelID
        selection.preferenceRevision = snapshot.app.settings.preferenceRevision
        selection.lookup = scope == .explicit
        if scope == .messageOnly { selection.messageOnly = true }
        let message = NewMessage(text: "Find Glassfin in the workspace.", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: scope == .ordinary ? nil : selection, expectedRoute: route,
            requestID: UUID())
        _ = try await service.message(in: destination.id, input: message, deviceID: f.peer)
        let claim = try #require(try await service.store.claimQueuedReply())
        let state = await service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        var turn = try await TurnSession(pin, latest: fixedState(state), work: claim.run, model: f.model,
                                         registry: registry, base: base)
        let proposal = #"{"requests":[{"op":"search_workspace","query":"Glassfin"}]}"#
        #expect(turn.needsLookup == (scope != .messageOnly))
        guard scope != .messageOnly else {
            // A successful search from the user's page does not grant the model access.
            #expect(pin.basis?.workspaceRead == nil)
            #expect(throws: StorageError.self) { try turn.plan(.lookup, model: f.model) }
            await #expect(throws: LookupFailure.self) { try await turn.evaluate(proposal, latest: fixedState(state)) }
            let direct = try turn.plan(.reply, model: f.model)
            let body = try direct.input.reviewableText()
            #expect(direct.input.currentMessage.text == message.text)
            #expect(!body.contains("Glassfin opens") && !body.contains(marker))
            #expect(direct.dependencies.lookup.isEmpty && direct.verifiedIDs.isEmpty)
            let policy = DispatchPolicy(claim: claim, model: f.model, plan: direct, registry: registry)
            let result = try await localGateway(service).invoke(policy)
            try await service.store.update { current in
                try policy.validate(current, verifyFiles: false)
                try current.completeReply(claim, model: f.model, result: result, trace: direct.trace, history: direct.input.history)
            }
            let finished = await service.store.snapshot()
            let sent = finished.context.calls.values.filter { $0.taskID == claim.run.id && $0.dispatchedAt != nil }
            #expect(sent.count == 1 && sent.first?.purpose == .reply && sent.first?.receivedAt != nil)
            return
        }
        let first = try turn.plan(.lookup, model: f.model)
        let menu = try first.input.reviewableText()
        #expect(menu.contains("search_workspace(query)") && !menu.contains("Glassfin opens") && !menu.contains(marker))
        _ = try await turn.evaluate(proposal, latest: fixedState(state))
        let lookup = try turn.plan(.lookup, model: f.model)
        let directory = try lookup.input.reviewableText()
        #expect(directory.contains("Glassfin opens"))
        #expect(directory.contains(marker) == (mode == "visible" || mode == "independent"))
        if mode == "visible" {
            // Pausing the source chat invalidates its prepared directory.
            let prepared = DispatchPolicy(claim: claim, model: f.model, plan: lookup, registry: registry)
            try prepared.validate(state)
            var paused = state
            try paused.editMemory(.init(paused.memorySettings.revision, .automatic(.chat(f.chat.id), false)), device: f.owner)
            #expect(throws: ApprovalExpired.self) { try prepared.validate(paused) }

            // Forgetting a saved note separately retires its derived title
            // from cross-chat lookup without deleting either exchange.
            var withdrawn = state
            try Self.forgetNote(from: opening.origin, chat: f.chat.id, device: f.owner, in: &withdrawn)
            #expect(throws: ApprovalExpired.self) { try prepared.validate(withdrawn) }
            await #expect(throws: StorageError.self) {
                try await gateway.readWorkspace(hit.source, caller: page, in: withdrawn)
            }
            // A missing old title receipt is not proof of a manual name.
            withdrawn.context.calls = withdrawn.context.calls.filter { $0.value.purpose != .title }
            let updated = try await gateway.searchWorkspace(search, caller: page, in: withdrawn)
            let fresh = try #require(updated.hits.first { $0.source.id == second.claim.origin })
            #expect(!fresh.title.contains(marker))
            #expect(try await gateway.readWorkspace(fresh.source, caller: page, in: withdrawn) == text)
        }
        let handle = try #require(directory.firstMatch(of: /w[0-9a-f]{12}/)?.output)
        let op = #"{"requests":[{"op":"read_workspace","handle":"\#(handle)"}]}"#
        let read = try await turn.evaluate(op, latest: fixedState(state))
        try #require(read.verified == 1)
        let plan = try turn.plan(.reply, model: f.model)
        let body = try plan.input.reviewableText()
        #expect(body.contains(text) && body.contains(marker) == (mode == "independent"))
        let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: registry)
        let result = try await localGateway(service).invoke(policy)
        try await service.store.update { current in
            try policy.validate(current, verifyFiles: false)
            try current.completeReply(claim, model: f.model, result: result, trace: plan.trace, history: plan.input.history)
        }
        let end = await service.store.snapshot()
        let trace = try gateway.trace(claim.run.id, device: f.owner, in: end)
        let cite = try #require(trace.sources.first { $0.location.workspaceSource == hit.source })
        #expect(!cite.label.contains(marker))
        guard case let .workspace(source, draft) = try gateway.resolveCitation(claim.run.id, key: cite.id,
                                                                               device: f.owner, in: end) else {
            Issue.record("Missing reference to the second message.")
            return
        }
        let reopened = try await gateway.readWorkspace(source, caller: .page(device: f.owner, draft: draft), in: end)
        #expect(reopened == text)
    }
}
