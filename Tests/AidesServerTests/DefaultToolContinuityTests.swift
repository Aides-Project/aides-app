#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct DefaultToolContinuityTests {
    @Test(arguments: [false, true])
    func referenceAndLocalPageAreIndependent(_ picked: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let store = service.store
        let chat = ContinuityConversation(fixture: f)
        let old = try await chat.reply("Larkspur43 sample.", answer: "Another message.")
        let (_, seed) = try await RecordBindingTests().prepare(f, "Setup")
        let destination = Chat(title: "Studio meeting", role: .task, areaID: f.chat.areaID)
        try await store.update { state in
            _ = try state.cancelReply(seed.run.id)
            state.app.chats.append(destination)
            state.revise()
        }
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        let before = await live()
        let draft = OptionsRequest(destination)
        var selection = TurnSelection(revision: try #require(before.contextRevision))
        selection.modelID = f.model.id
        selection.preferenceRevision = before.app.settings.preferenceRevision
        if picked {
            let search = WorkspaceSearchRequest(workspace: try #require(before.workspaceID),
                                                draft: draft, query: "Larkspur43", kind: .message)
            let result = try await OperationGateway(registry: chat.registry).searchWorkspace(search,
                caller: .page(device: f.peer, draft: draft), in: before)
            selection.workspaceSources = [try #require(result.hits.first { $0.source.id == old.claim.origin }?.source)]
        }
        let input = NewMessage(text: "Compare a card with a note.", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, selection: picked ? selection : nil,
            expectedRoute: ChatModelRoute(f.model, in: before.app), requestID: UUID())
        _ = try await service.message(in: destination.id, input: input, deviceID: f.peer)
        let claim = try #require(try await store.claimQueuedReply())
        let start = await live()
        let pin = try #require(start.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: start)
        var turn = try await TurnSession(pin, latest: live, work: claim.run, model: f.model, registry: chat.registry,
                                         base: base, componentStore: store, componentHost: service.host)
        if !picked {
            _ = try turn.prepareLookup(model: f.model)
            _ = try await turn.evaluate(#"{"requests":[{"op":"search_workspace","query":"Larkspur43"}]}"#, latest: live)
            let directory = try turn.plan(.lookup, model: f.model).input.reviewableText()
            let handle = try #require(directory.firstMatch(of: /w[0-9a-f]{12}/).map { String($0.output) })
            let table = try #require(turn.offers.first { $0.op == "read_operation" && $0.name.contains("Studio Index") })
            let read = #"{"op":"read_workspace","handle":"\#(handle)"}"#
            let list = #"{"op":"read_operation","handle":"\#(table.handle)","input":{"ids":["Q74"],"limit":1},"column":"note"}"#
            let wrong = #"{"op":"read_workspace","handle":"\#(handle)0"}"#
            let search = #"{"op":"search_workspace","query":"Studio"}"#
            for pair in [[read, list.replacingOccurrences(of: "note", with: "unknown")], [list, wrong], [list, search]] {
                var copy = turn
                await #expect(throws: LookupFailure.self) {
                    try await copy.evaluate(#"{"requests":[\#(pair.joined(separator: ","))]}"#, latest: live)
                }
                #expect(copy.reads == turn.reads)
                #expect((await live()).agentReceipts(claim.run.id).isEmpty)
            }
            var removed = await live()
            removed.context.forgotten[old.claim.origin] = true
            let revoked = removed
            var copy = turn
            await #expect(throws: (any Error).self) {
                try await copy.evaluate(#"{"requests":[\#(list),\#(read)]}"#, latest: { revoked })
            }
            #expect((await live()).agentReceipts(claim.run.id).isEmpty)
            _ = try await turn.evaluate(#"{"requests":[{"op":"read_workspace","handle":"\#(handle)"}]}"#, latest: live)
        }
        try #require(turn.usedWorkspace && turn.needsLookup)
        _ = try turn.prepareLookup(model: f.model)
        let handle = try #require(turn.offers.first { $0.op == "read_operation" && $0.name.contains("Studio Index") }?.handle)
        #expect(!turn.offers.contains { $0.op == "invoke_operation" })
        let read = RecordBindingTests().read(handle, #"{"ids":["Q74"],"limit":1}"#, column: "note")
        _ = try await turn.evaluate(read, latest: live)
        let plan = try turn.plan(.reply, model: f.model)
        let answer = try plan.input.reviewableText()
        #expect(answer.contains("Larkspur43") && answer.contains("Studio-new") && !answer.contains("Harbor-new"))
        let state = await live()
        #expect(state.agentReceipts(claim.run.id).count == 1)
        try DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry).validate(state)
    }

    @Test(arguments: [false, true])
    func cloudDirectoryAloneDoesNotCloseFollowUp(_ afterLookup: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let (_, seed) = try await RecordBindingTests().prepare(f, "Setup")
        let connection = CloudConnection(method: .openAIKey, isEnabled: true, modelCount: 1, credentialRevision: 1)
        let model = ModelProfile(name: "Synthetic", kind: .openAI, endpoint: "", model: "fixture",
                                 hasCredential: true, connectionID: connection.id)
        try await service.store.update { state in
            _ = try state.cancelReply(seed.run.id)
            state.app.cloudConnections = [connection]
            state.app.models = [model]
            state.app.settings.defaultModelID = model.id
            for var binding in state.bindings ?? [] where binding.area == f.chat.areaID && binding.kind == .connector {
                binding.eligible = true
                try state.bind(binding)
            }
            state.revise()
        }
        let start = try await service.bootstrap(deviceID: f.peer)
        let route = try #require(ChatModelRoute(model, in: start.state))
        let request = NewMessage(text: "Draft a welcome.", modelID: model.id, approveCloud: true,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, expectedRoute: route, requestID: UUID())
        _ = try await service.message(in: f.chat.id, input: request, deviceID: f.peer)
        let claim = try #require(try await service.store.claimQueuedReply())
        if afterLookup {
            try await service.store.update { state in
                try state.reserveCall(UUID(), for: claim, purpose: .lookup, modelID: model.id)
            }
        }
        let state = await service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        #expect(pin.basis?.operationGrants?.count == 2)
        let modes = pin.followUpModes(in: state)
        if afterLookup { #expect(modes == [.queue]) } else { #expect(modes == nil) }
        let follow = ChatFollowUpRequest(workspaceID: start.cursor.workspaceID, chatID: f.chat.id,
            taskID: claim.run.id, originMessageID: claim.origin, attemptID: claim.owner.attemptID,
            requestID: UUID(), mode: afterLookup ? .queue : .steer, text: "Use short sentences.",
            expectedRoute: route, approveCloud: true, cloudPreferenceRevision: start.state.settings.preferenceRevision)
        _ = try await service.followUp(in: f.chat.id, input: follow, deviceID: f.peer)
        #expect(await service.store.snapshot().agentReceipts(claim.run.id).isEmpty)
    }
}
#endif
