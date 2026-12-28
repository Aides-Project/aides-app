import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct WorkspaceMessagePermissionTests {
    private func seed(_ f: OperationFixture) async throws -> Chat {
        let chat = ContinuityConversation(fixture: f)
        try await chat.reply("The Stonehaven stage is painted cedar red.", answer: "Independent reply: DUSK53.")
        let destination = Chat(title: "Poster notes", role: .task)
        try await f.service.store.update { state in
            state.app.chats.append(destination)
            state.revise()
        }
        return destination
    }

    private func submit(_ f: OperationFixture, in chat: Chat, selected: WorkspaceSource? = nil) async throws -> ClaimedReply {
        let state = await f.service.store.snapshot()
        var choice = TurnSelection(revision: state.contextRevision ?? 0)
        choice.modelID = f.model.id
        if let selected { choice.workspaceSources = [selected] }
        let message = NewMessage(text: selected == nil ? "Find Stonehaven in the workspace." : "What color was chosen?",
            modelID: f.model.id, approveCloud: false, cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, selection: selected == nil ? nil : choice)
        _ = try await f.service.message(in: chat.id, input: message, deviceID: f.peer)
        return try #require(try await f.service.store.claimQueuedReply())
    }

    @Test func pausedChatPermitsOnlyTheExactSelectedMessage() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let destination = try await seed(f)
        try await f.service.store.update { state in
            try state.editMemory(.init(state.contextRevision ?? 0, .automatic(.chat(f.chat.id), false)), device: f.owner)
        }
        let snapshot = await f.service.store.snapshot()
        let draft = OptionsRequest(destination)
        let gateway = OperationGateway(registry: chat.registry)
        let page = WorkspaceCaller.page(device: f.peer, draft: draft)
        let workspace = try #require(snapshot.workspaceID)
        let search = WorkspaceSearchRequest(workspace: workspace, draft: draft, query: "Stonehaven", kind: .message)
        let candidates = try await gateway.searchWorkspace(search, caller: page, in: snapshot)
        let chosen = try #require(candidates.hits.first?.source)
        let other = WorkspaceSearchRequest(workspace: workspace, draft: draft, query: "DUSK53", kind: .message)
        let neighbors = try await gateway.searchWorkspace(other, caller: page, in: snapshot)
        let sibling = try #require(neighbors.hits.first?.source)
        #expect(chosen.localOnly && chosen.chat == f.chat.id && sibling.chat == chosen.chat && sibling.id != chosen.id)
        #expect(try await gateway.readWorkspace(chosen, caller: page, in: snapshot).contains("cedar red"))

        let cloud = ModelProfile(name: "Synthetic cloud", kind: .openAI, endpoint: "", model: "test")
        var proposed = TurnSelection(revision: snapshot.contextRevision ?? 0)
        proposed.modelID = cloud.id
        proposed.workspaceSources = [chosen]
        #expect(throws: (any Error).self) { try snapshot.validateSelection(proposed, chat: destination, model: cloud) }

        let claim = try await submit(f, in: destination, selected: chosen)
        let state = await f.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        #expect(pin.basis?.workspaceRead?.hasSearchTargets == false)
        #expect(try await gateway.searchWorkspace(search, caller: .run(pin), in: state).hits.isEmpty)
        #expect(try await gateway.searchWorkspace(other, caller: .run(pin), in: state).hits.isEmpty)
        await #expect(throws: (any Error).self) { try await gateway.readWorkspace(sibling, caller: .run(pin), in: state) }
        let plan = try await chat.plan(claim)
        #expect(plan.dependencies.mandatory.contains(.workspace(chosen)))
        #expect(plan.trace.sources.compactMap(\.location.workspaceSource) == [chosen])
        let text = try plan.input.reviewableText()
        #expect(text.contains("cedar red") && !text.contains("DUSK53"))
        let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
        let restored = try AppJSON.decoder().decode(ContextRequest.self, from: AppJSON.encoder().encode(pin))
        var reopened = state
        reopened.context.requests[claim.run.id] = restored
        try reopened.editMemory(.init(reopened.contextRevision ?? 0, .automatic(.chat(f.chat.id), true)), device: f.owner)
        try policy.validate(reopened)
        try reopened.validateWorkspaceSource(chosen, for: restored)
        #expect(throws: (any Error).self) { try reopened.validateWorkspaceSource(sibling, for: restored) }

        var revoked = state
        try revoked.editMemory(.init(revoked.contextRevision ?? 0, .exclude(chosen.id, true)), device: f.owner)
        #expect(throws: ApprovalExpired.self) { try policy.validate(revoked) }
        try await chat.complete(claim, plan)
        let completed = await f.service.store.snapshot()
        #expect(completed.runs.first { $0.id == claim.run.id }?.status == .completed)
    }

    private func session(_ chat: ContinuityConversation, pin: ContextRequest, work: Run,
                         state: ServerState, recovering: Bool = false) async throws -> TurnSession {
        let model = chat.fixture.model
        let base = try ChatContextPreparation.prepare(work: work, model: model, snapshot: state)
        return try await TurnSession(pin, latest: fixedState(state), work: work, model: model,
                                     registry: chat.registry, base: base, recovering: recovering)
    }

    @Test func aPausedSourceRevokesAutomaticDispatchAndRecoveryEvenAfterReenable() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let destination = try await seed(f)
        let claim = try await submit(f, in: destination)
        let state = await f.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        var turn = try await session(chat, pin: pin, work: claim.run, state: state)
        _ = try turn.plan(.lookup, model: f.model)
        let search = #"{"requests":[{"op":"search_workspace","query":"Stonehaven"}]}"#
        _ = try await turn.evaluate(search, latest: fixedState(state))
        let directory = try turn.plan(.lookup, model: f.model).input.reviewableText()
        let handle = try #require(directory.firstMatch(of: /w[0-9a-f]{12}/)?.output)
        let read = #"{"requests":[{"op":"read_workspace","handle":"\#(handle)"}]}"#
        let result = try await turn.evaluate(read, latest: fixedState(state))
        #expect(result.verified == 1)
        let plan = try turn.plan(.reply, model: f.model)
        let source = try #require(plan.trace.sources.compactMap(\.location.workspaceSource).first)
        #expect(source.chat == f.chat.id && source.kind == .message)
        #expect(try plan.input.reviewableText().contains("cedar red"))
        let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
        try policy.validate(state)
        let checkpoint = try turn.evidence()
        let gateway = OperationGateway(registry: chat.registry)

        func restore(_ snapshot: ServerState) async throws {
            var copy = snapshot
            var resumedPin = pin
            resumedPin.attemptID = UUID()
            resumedPin.lookupCount = 2
            copy.context.requests[claim.run.id] = resumedPin
            var resumed = try await session(chat, pin: resumedPin, work: claim.run, state: copy, recovering: true)
            try await resumed.restore(checkpoint, latest: fixedState(copy))
            let restored = try resumed.plan(.reply, model: f.model)
            #expect(try restored.input.reviewableText().contains("cedar red"))
        }

        try await restore(state)
        var unrelated = state
        let third = Chat(title: "Unrelated", role: .task)
        unrelated.app.chats.append(third)
        try unrelated.editMemory(.init(unrelated.contextRevision ?? 0, .automatic(.chat(third.id), false)), device: f.owner)
        try policy.validate(unrelated)
        try await restore(unrelated)

        let path: [ContextScope] = [.chat(f.chat.id), .project(f.project.id), .area(try #require(f.project.areaID)), .global]
        for scope in path {
            var current = state
            for enabled in [false, true] {
                try current.editMemory(.init(current.contextRevision ?? 0, .automatic(scope, enabled)), device: f.owner)
                let refreshed = try MemoryWorkspaceAdapter().freeze(in: current)
                #expect(MemoryWorkspaceAdapter().allows(source, frozen: refreshed, in: current) == enabled)
                #expect(throws: ApprovalExpired.self) { try policy.validate(current) }
                await #expect(throws: (any Error).self) { try await gateway.readWorkspace(source, caller: .run(pin), in: current) }
                await #expect(throws: (any Error).self) { try await restore(current) }
            }
        }
    }
}
