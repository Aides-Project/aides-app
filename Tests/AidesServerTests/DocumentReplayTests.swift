#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

struct DocumentReplayTests {
    enum Step { case plain, compress, restore, inherited }

    @Test func storedDialogueIgnoresOldParentMetadata() async throws {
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
        #expect(state.context.traces[linked.claim.run.id]?.restricted == true)
        let latest = try ChatContextPreparation.prepare(work: next.run, model: f.model, snapshot: state)
        #expect(latest.history.contains { $0.sourceMessageID == id && $0.text == "At noon." })
        var hidden = state
        try hidden.removeFixtureExchange(containing: first.claim.origin)
        let removed = try ChatContextPreparation.prepare(work: next.run, model: f.model, snapshot: hidden)
        #expect(!removed.history.contains { $0.sourceMessageID == first.claim.origin })
        #expect(removed.history.contains { $0.sourceMessageID == id })
    }

    /// Both transports are in-process substitutes.
    @Test(arguments: [false, true])
    func correctionPersistsAcrossRecipientChangesAndLostReceipts(_ api: Bool) async throws {
        try await exercise(api: api, longConversation: false)
    }

    @Test func longPlainAPIChatMatchesTheLiveDocumentBeforeAnyWindowFit() async throws {
        try await exercise(api: true, longConversation: true)
    }

    private func exercise(api: Bool, longConversation: Bool) async throws {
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

        if longConversation {
            let text = "Atlas\n  let s = \"e\u{301}\"\n\n" + String(repeating: "东桥🌉", count: 1_700) + " 到站"
            var tasks = [UUID]()
            for i in 1...17 {
                let turn = try await submit("Atlas \(i):\n" + text, from: f.owner, "Stop \(i).")
                tasks.append(turn.run.id)
            }
            let ready = await store.snapshot()
            let next = try await claim("Look again.", from: f.peer)
            let current = await store.snapshot()
            let pin = try #require(current.context.requests[next.run.id])
            let live = try current.liveDocument(pin)
            let ids = live.pairs.map(\.reply.id)
            let retained = tasks.enumerated().filter { ids.contains($0.element) }.map { $0.offset + 1 }
            let liveText = live.pairs.flatMap { [$0.user.text, $0.reply.text] }
            let restricted = tasks.enumerated().filter { ready.context.traces[$0.element]?.restricted == true }.map { $0.offset + 1 }
            print("Ordinary API control / saved", retained, "/ restricted", restricted)
            #expect(!liveText.isEmpty)
            for device in [f.owner, f.peer] {
                let shown = try ready.currentChatDocument(chatID: f.chat.id, device: device)
                #expect(shown.entries.count == liveText.count)
                #expect(zip(shown.entries, liveText).allSatisfy { $0.text.utf8.elementsEqual($1.utf8) })
            }
            return
        }

        let original = try await submit("Where is the boat?", from: f.owner, "Dock 17 by the red lighthouse.")
        // Offer ordinary discovery even when a short conversation fits.
        _ = try await submit("Separate topic.", from: f.owner, "Other conversation only.", chatID: other.id)
        let folded = try await submit("Organize the boat details.", from: f.peer, "Done.", step: .compress)
        let compact = await store.snapshot()
        for viewer in [f.owner, f.peer] {
            let view = try compact.currentChatDocument(chatID: f.chat.id, device: viewer)
            #expect(view.entries.map(\.role) == [nil, .user, .assistant])
            #expect(view.entries.map(\.text) == ["Dock 17", "Organize the boat details.", "Done."])
        }
        let corrected = try await submit("We moved to Dock 29.", from: f.owner, "Noted the new departure point.")
        let restored = try await submit("Restore the full record.", from: f.peer, "Reopened.", step: .restore)
        let inherited = try await submit("Keep the updated route.", from: f.peer, "Acknowledged.", step: .inherited)
        let reopened = try await AidesService(host: service.host)
        let live = await reopened.store.snapshot()
        for viewer in [f.owner, f.peer] {
            let view = try live.currentChatDocument(chatID: f.chat.id, device: viewer)
            #expect(view.entries.map(\.text) == ["Where is the boat?", "Dock 17 by the red lighthouse.",
                "Organize the boat details.", "Done.", "We moved to Dock 29.", "Noted the new departure point.",
                "Restore the full record.", "Reopened.", "Keep the updated route.", "Acknowledged."])
        }
        let next = try await claim("Where shall I go?", from: f.peer)
        let state = await store.snapshot()
        let pin = try #require(state.context.requests[next.run.id])
        let summary = try #require(state.context.requests[folded.run.id]?.documentChanges?.first)
        let expected = [original, folded, corrected, restored, inherited].map(\.run.id)
        func history(_ snapshot: ServerState, _ device: UUID) throws -> ChatHistory {
            let chat = try #require(snapshot.app.chats.first { $0.id == f.chat.id })
            let index = try #require(chat.messages.firstIndex { $0.id == next.origin })
            return ChatHistory(snapshot, chat: chat, before: index, work: next.run, local: !api, viewingDevice: device)
        }
        #expect(state.context.calls[summary.call]?.documentFrame?.isolated == true)
        for viewer in [f.peer, f.owner] {
            let accepted = try history(state, viewer)
            #expect(accepted.saved.map(\.reply.id) == expected)
            #expect(accepted.automaticRecent.contains { $0.id == corrected.origin && $0.text.contains("Dock 29") })
        }
        #expect(try history(state, UUID()).saved.isEmpty)
        var legacy = state
        legacy.context.calls = [:]
        for run in expected {
            legacy.context.requests[run] = nil
            legacy.context.traces[run] = nil
        }
        if api { legacy.app.cloudConnections = [] }
        #expect(try history(legacy, f.owner).saved.map(\.reply.id) == expected)
        var forgotten = state
        forgotten.context.forgotten[original.origin] = true
        #expect(try history(forgotten, f.owner).saved.map(\.reply.id) == expected)
        try forgotten.removeFixtureExchange(containing: original.origin)
        #expect(try history(forgotten, f.owner).saved.map(\.reply.id) == Array(expected.dropFirst()))
        #expect(try forgotten.liveDocument(pin).pairs.map(\.source.reply) == Array(expected.dropFirst()))
    }
}
#endif
