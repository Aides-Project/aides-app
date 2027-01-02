#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct DefaultWorkspaceDiscoveryTests {
    /// Only the synthetic local seed uses a provider. The second device's
    /// planner and answer are inspected before any model transport.
    @Test(arguments: [false, true], [false, true])
    func ordinaryTurnMustSearchThenOpenOnlyEligibleSources(_ cloud: Bool, _ aide: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let conversation = ContinuityConversation(fixture: f)
        let old = try await conversation.reply("Larkspur43 local CM61.", answer: "Separate reply FL85.")
        let area = try #require(f.chat.areaID)
        let connection = CloudConnection(method: .chatGPTSubscription, isEnabled: true, credentialRevision: 4)
        let model = cloud
            ? ModelProfile(name: "Fake", kind: .chatGPT, endpoint: "", model: "synthetic",
                           hasCredential: true, connectionID: connection.id)
            : f.model
        let destination = aide
            ? Chat.aide(name: "Meeting", modelID: model.id, greeting: "Hello from the agent KB82.")
            : Chat(title: "Meeting", role: .task)
        let store = f.service.store
        let sharedID = try await store.update { state in
            state.app.chats.append(destination)
            if cloud {
                state.app.cloudConnections = [connection]
                state.app.models.append(model)
            }
            state.revise()
            var note = ContextNote(scope: .area(area), topic: "Reviewed", value: "Larkspur43 shared ST64.")
            note.eligible = true
            if cloud {
                let hidden = ContextNote(scope: .area(area), topic: "RestrictedNoteTU61", value: "Larkspur43 protected TK73.")
                for entry in [note, hidden] {
                    try state.editMemory(.init(state.memorySettings.revision, .save(entry)), device: f.owner)
                }
            }
            return note.id
        }
        let start = await store.snapshot()
        let input = NewMessage(inputPolicyVersion: AppState.currentInputPolicy, text: "Review the plan.", modelID: model.id,
            approveCloud: cloud, cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil,
            expectedRoute: try #require(ChatModelRoute(model, in: start.app)), requestID: UUID())
        _ = try await f.service.message(in: destination.id, input: input, deviceID: f.peer)
        let claim = try #require(try await store.claimQueuedReply())
        let state = await store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        #expect(pin.selection == nil && pin.basis?.defaultTools == true && pin.permitsWorkspaceDiscovery)
        let base = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: state)
        let live = fixedState(state)
        let seed = try await TurnSession(pin, latest: live, work: claim.run, model: model,
                                         registry: conversation.registry, base: base)
        var turn = seed
        let initial = try turn.plan(.lookup, model: model).input.reviewableText()
        #expect(initial.contains("search_workspace(query)") && !initial.contains("Larkspur43"))
        let result = try await turn.evaluate(#"{"requests":[{"op":"search_workspace","query":"Larkspur43"}]}"#,
                                              latest: live)
        #expect(result.gained && result.verified == 0)
        let unopened = try turn.plan(.reply, model: model)
        #expect(unopened.verifiedIDs.isEmpty && unopened.trace.sources.isEmpty)
        #expect(try !unopened.input.reviewableText().contains("Larkspur43"))
        let directory = try turn.plan(.lookup, model: model).input.reviewableText()
        let handles = Set(directory.matches(of: /w[0-9a-f]{12}/).map { String($0.output) })
        try #require(handles.count == 1)
        let handle = try #require(handles.first)
        if cloud { #expect(!directory.contains("Larkspur43") && !directory.contains("RestrictedNoteTU61")) }
        _ = try await turn.evaluate(#"{"requests":[{"op":"read_workspace","handle":"\#(handle)"}]}"#, latest: live)
        let plan = try turn.plan(.reply, model: model)
        let sources = plan.trace.sources.compactMap(\.location.workspaceSource)
        let id = cloud ? sharedID : old.claim.origin
        #expect(sources.map(\.id) == [id])
        let opened = try #require(sources.first)
        #expect(opened.localOnly == !cloud && !opened.signature.isEmpty)
        let body = try plan.input.reviewableText()
        #expect(body.contains(cloud ? "shared ST64" : "local CM61"))
        #expect(!body.contains("KB82"))
        #expect(plan.input.blocks.contains { $0.citation == "aide" } == aide)
        #expect(!body.contains("FL85") && !body.contains("TK73"))
        if cloud { #expect(!body.contains("CM61")) }
        let policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: conversation.registry)
        try policy.validate(state)
        var revoked = state
        if cloud {
            try revoked.editMemory(.init(revoked.memorySettings.revision, .forget(id)), device: f.owner)
        } else {
            try revoked.editMemory(.init(revoked.memorySettings.revision, .automatic(.chat(f.chat.id), false)),
                                   device: f.owner)
        }
        #expect(throws: ApprovalExpired.self) { try policy.validate(revoked) }
        let gateway = OperationGateway(registry: conversation.registry)
        let denied = revoked
        await #expect(throws: (any Error).self) {
            try await gateway.readWorkspace(opened, caller: .run(pin), in: denied)
        }
    }

    @Test func aSavedTurnWithAFileKeepsChatTextWithoutReusingTheAttachment() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let first = try await chat.reply("Amber HJ48.", answer: "Proposal LD82.")
        let file = try await chat.reply("Summarize.", file: .init(name: "single.txt", text: "Private EW67"), answer: "Once CU94.")
        let latest = try await chat.reply("New issue.", answer: "OK.")
        let claim = try await chat.submit("What was agreed?", peer: true)
        let state = await f.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        // Saved chat text remains in the same conversation. Access to the
        // original file is scoped to the earlier request, not its successors.
        let turns = [first, file, latest].flatMap { [$0.claim.origin, $0.claim.run.id] }
        #expect(base.history.compactMap(\.sourceMessageID) == turns)
        var turn = try await TurnSession(pin, latest: fixedState(state), work: claim.run, model: f.model,
                                         registry: chat.registry, base: base)
        let plan = try turn.plan(.reply, model: f.model)
        #expect(plan.input.history.compactMap(\.sourceMessageID) == turns)
        #expect(plan.input.attachments.isEmpty && plan.trace.sources.isEmpty)
        let text = try plan.input.reviewableText()
        #expect(text.contains("HJ48") && text.contains("LD82") && text.contains("CU94"))
        #expect(!text.contains("EW67") && !text.contains("single.txt"))
        try DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry).validate(state)
    }
}
#endif
