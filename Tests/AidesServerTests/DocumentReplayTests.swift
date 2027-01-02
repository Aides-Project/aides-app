#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

struct DocumentReplayTests {
    enum Step { case plain, compress, restore, inherited }

    @Test func documentCaptureLeavesTheSeparateLocalParentProofIntact() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let first = try await chat.reply("What are we packing?", answer: "A picnic blanket.")
        let linked = try await chat.reply("Where is it?", answer: "The hall cupboard.")
        try await chat.restoreLegacyParents([first.claim.run.id], for: linked.claim)
        let current = try await chat.submit("When are we leaving?")
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
                                 exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
        let gateway = ModelGateway(host: f.service.host, store: f.service.store, chatGPT: f.service.chatGPT,
                                   localModels: f.service.localModels, client: client)
        let runtime = AgentRuntime(current, gateway: gateway, notifications: ReplyNotifications(),
                                   registry: chat.registry, useLoop: true)
        let status = await ModelClient.$stubReceiver.withValue({ request in
            let planning = Flagship.Frame.isLookup(request.context.applicationInstructions)
            return ModelOutput(text: planning ? #"{"action":"answer"}"# : "At noon.", inputTokens: 10, outputTokens: 3)
        }) { await runtime.run() }
        try #require(status == .completed)
        let next = try await chat.submit("Continue planning.")
        let state = await f.service.store.snapshot()
        let id = current.run.id
        #expect(state.context.traces[id]?.localHistory?[linked.claim.run.id] != nil)
        #expect(state.context.requests[id]?.documentReplyCall == nil)
        let latest = try ChatContextPreparation.prepare(work: next.run, model: f.model, snapshot: state)
        #expect(latest.history.contains { $0.sourceMessageID == id && $0.text == "At noon." })
        var hidden = state
        hidden.contextVisibility = [first.claim.origin: 0]
        let removed = try ChatContextPreparation.prepare(work: next.run, model: f.model, snapshot: hidden)
        #expect(!removed.history.contains { $0.sourceMessageID == id })
    }

    /// Both transports are in-process substitutes. Only the normally admitted
    /// conversation, fit, handoff, accounting and completed response can make
    /// an exchange eligible. No test constructs an accepted proof.
    @Test(arguments: [false, true])
    func onlyCurrentCompleteEvidenceCanCarryTheCorrection(_ api: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let store = service.store
        let model: ModelProfile
        if api {
            let connection = CloudConnection(method: .openAIKey, isEnabled: true, modelCount: 1, credentialRevision: 1)
            let profile = ModelProfile(name: "Synthetic", kind: .openAI, endpoint: "", model: "fixture",
                                       hasCredential: true, connectionID: connection.id)
            try await store.update { state in
                state.app.models.append(profile)
                state.app.cloudConnections = [connection]
                state.revise()
            }
            let initial = await store.snapshot()
            let key = try initial.keyFiles(for: connection).id(for: profile)
            try service.host.saveAPIKey("fixture-only", for: key)
            model = profile
        } else { model = f.model }
        let start = await store.snapshot()
        let route = try #require(ChatModelRoute(model, in: start.app))
        let other = Chat(title: "Second chat", role: .task, projectID: f.project.id, areaID: f.project.areaID)
        try await store.update { state in
            state.app.chats.append(other)
            state.revise()
        }
        func claim(_ question: String, from device: UUID, chatID: UUID? = nil) async throws -> ClaimedReply {
            let input = NewMessage(text: question, modelID: model.id, approveCloud: api,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                toolkitResourceID: nil, toolkitMailAccountID: nil, expectedRoute: route)
            _ = try await service.message(in: chatID ?? f.chat.id, input: input, deviceID: device)
            return try #require(try await store.claimQueuedReply())
        }
        func submit(_ prompt: String, from device: UUID, _ answer: String, step: Step = .plain,
                    chatID: UUID? = nil) async throws -> ClaimedReply {
            let current = try await claim(prompt, from: device, chatID: chatID)
            let sent = Mutex<[String]>([])
            @Sendable func next(_ instructions: String, _ body: String) throws -> String {
                let index = sent.withLock { calls in calls.append(body); return calls.count }
                try #require(index <= 4)
                if chatID == nil { #expect(!body.contains("Other conversation only")) }
                guard Flagship.Frame.isLookup(instructions) else { return answer }
                if step == .restore && index == 1 {
                    let token = try #require(instructions.components(separatedBy: #""version":""#).last).prefix(12)
                    return #"{"context":{"version":"\#(token)","restore":"t1"}}"#
                }
                if step == .compress && index <= 2 {
                    let token = try #require(instructions.components(separatedBy: #""version":""#).last).prefix(12)
                    return index == 1
                        ? #"{"context":{"version":"\#(token)","read":"t1","offset":0}}"#
                        : #"{"context":{"version":"\#(token)","compress":"t1","summary":"Dock 17"}}"#
                }
                return #"{"action":"answer"}"#
            }
            let client = ModelClient(exchange: { request in
                let bytes = try #require(request.httpBody)
                let object = try ComponentJSONDocument.decode(bytes, path: "request")
                let instructions = try #require(object["instructions"]?.stringValue)
                let reply = try next(instructions, String(decoding: bytes, as: UTF8.self))
                let text = String(decoding: try JSONEncoder().encode(reply), as: UTF8.self)
                let json = #"{"status":"completed","output":[{"type":"message","status":"completed","role":"assistant","content":[{"type":"output_text","text":\#(text)}]}],"usage":{"input_tokens":21,"output_tokens":4}}"#
                return HTTPPayload(statusCode: 200, body: Data(json.utf8))
            }, exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
            let gateway = ModelGateway(host: service.host, store: store, chatGPT: service.chatGPT,
                                       localModels: service.localModels, client: client)
            let runtime = AgentRuntime(current, gateway: gateway, notifications: ReplyNotifications(),
                                       registry: ContinuityConversation(fixture: f).registry, useLoop: true)
            let status = await ModelClient.$stubReceiver.withValue({ request in
                let reply = try next(request.context.applicationInstructions, request.context.reviewableText())
                return ModelOutput(text: reply, inputTokens: 21, outputTokens: 4)
            }) { await runtime.run() }
            try #require(status == .completed)
            let frames = sent.withLock { $0 }
            if step == .compress {
                try #require(frames.count == 4)
                #expect(frames[1].contains("red lighthouse"))
                #expect(frames[3].contains("Dock 17") && !frames[3].contains("red lighthouse"))
            } else if step == .inherited {
                let final = try #require(frames.last)
                #expect(final.contains("Dock 29") && final.contains("red lighthouse"))
            }
            return current
        }

        let original = try await submit("Where is the boat?", from: f.owner, "Dock 17 by the red lighthouse.")
        // Offer ordinary discovery even when a short conversation fits.
        _ = try await submit("Separate topic.", from: f.owner, "Other conversation only.", chatID: other.id)
        let folded = try await submit("Organize the boat details.", from: f.peer, "Done.", step: .compress)
        let corrected = try await submit("We moved to Dock 29.", from: f.owner, "Noted the new departure point.")
        let restored = try await submit("Restore the full record.", from: f.peer, "Reopened.", step: .restore)
        let inherited = try await submit("Keep the updated route.", from: f.peer, "Acknowledged.", step: .inherited)
        let next = try await claim("Where shall I go?", from: f.peer)
        let state = await store.snapshot()
        let pin = try #require(state.context.requests[next.run.id])
        let summary = try #require(state.context.requests[folded.run.id]?.documentChanges?.first)
        let stored = try #require(state.context.requests[corrected.run.id]?.documentReplyCall)
        let receipt = try #require(state.context.calls[stored]?.documentFrame)
        #expect(receipt.entries.contains { $0.fragment?.change == summary.call })
        #expect(receipt.entries.contains { $0.id == folded.run.id })
        let finalID = try #require(state.context.requests[inherited.run.id]?.documentReplyCall)
        let final = try #require(state.context.calls[finalID]?.documentFrame)
        #expect(final.entries.contains { $0.id == corrected.run.id })
        #expect(!final.entries.contains { $0.fragment != nil })
        #expect(state.context.traces[corrected.run.id]?.restricted == true)
        #expect(!state.canReplay(corrected.run, for: pin, local: !api))
        func history(_ live: ServerState, _ viewer: UUID) throws -> ChatHistory {
            let chat = try #require(live.app.chats.first { $0.id == f.chat.id })
            let index = try #require(chat.messages.firstIndex { $0.id == next.origin })
            return ChatHistory(live, chat: chat, before: index, work: next.run, local: !api, viewingDevice: viewer)
        }
        for viewer in [f.peer, f.owner] {
            let accepted = try history(state, viewer)
            #expect(accepted.documentPairs == Set([folded.run.id, corrected.run.id, restored.run.id, inherited.run.id]))
            #expect(accepted.restrictedIDs.contains(corrected.run.id))
            #expect(accepted.localPairs[corrected.run.id] == nil)
            #expect(accepted.automaticRecent.contains { $0.id == corrected.origin && $0.text.contains("Dock 29") })
        }
        #expect(try history(state, UUID()).documentPairs.isEmpty)
        func stripped(_ change: (inout ServerState) -> Void) throws -> Bool {
            var copy = state
            change(&copy)
            let replay = try history(copy, f.owner)
            return [corrected, restored, inherited].allSatisfy {
                !replay.documentPairs.contains($0.run.id) && replay.order[$0.origin] == nil && replay.order[$0.run.id] == nil
            }
        }
        #expect(try stripped { $0.context.forgotten[original.origin] = true })
        #expect(try stripped { $0.contextVisibility = [original.origin: 0] })
        #expect(try stripped { $0.contextVisibility = [folded.origin: 0] })
        #expect(try stripped { $0.context.requests[folded.run.id]?.documentChanges = nil })
        #expect(try stripped { $0.context.calls[summary.call]?.documentFrame = nil })
        #expect(try stripped { $0.context.calls[summary.call]?.receivedAt = nil })
        #expect(try stripped { $0.context.calls[stored]?.receivedAt = nil })
        #expect(try stripped { $0.context.calls[stored]?.documentFrame?.replay = nil })
        #expect(try stripped { $0.context.requests[folded.run.id]?.documentReplyCall = stored })
        #expect(try stripped { $0.context.traces[folded.run.id]?.restricted = false })
        #expect(try stripped {
            $0.context.traces[folded.run.id]?.sources = [
                .init(id: "R1", kind: .memory, location: .init(UUID()), label: "Unrelated")
            ]
        })
        let chat = try #require(state.app.chats.firstIndex { $0.id == f.chat.id })
        for target in [original.run.id, folded.run.id, corrected.run.id] {
            let i = try #require(state.app.chats[chat].messages.firstIndex { $0.id == target })
            #expect(try stripped {
                $0.app.chats[chat].messages[i] = Message("Different text.", role: .assistant, id: target)
            })
        }
        #expect(try stripped { $0.context.requests[corrected.run.id]?.needsNewApproval = true })
        #expect(try stripped { $0.context.requests[next.run.id]?.documentSequence = nil })
        #expect(try stripped { $0.context.requests[folded.run.id]?.steeredReplyID = UUID() })
        #expect(try stripped { $0.app.devices.removeAll { $0.id == f.peer } })
        if api {
            #expect(try stripped { $0.app.cloudConnections = [] })
        }
    }
}
#endif
