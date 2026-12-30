#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing
import struct Vapor.Abort

/// The provider is replaced after dispatch authorization. Check the same words
/// as user input, stored reply, eligible history and explicitly excluded history.
struct SubmittedTextDeliveryTests {
    enum Route: CaseIterable, Sendable { case api, subscription, local }

    private struct Frame: Sendable {
        let current: String
        let history: [String]
        let roles: [String]
        let envelope: String

        init(_ request: URLRequest) throws {
            let data = try #require(request.httpBody)
            let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let messages = try #require(body["input"] as? [[String: Any]])
            let last = try #require(messages.last)
            try #require(last["role"] as? String == "user")
            let blocks = last["content"] as? [[String: Any]]
            let text = (last["content"] as? String) ?? (blocks?.last?["text"] as? String)
            current = try #require(text)
            history = try messages.dropLast().map { item in try #require(item["content"] as? String) }
            roles = try messages.dropLast().map { item in try #require(item["role"] as? String) }
            envelope = String(decoding: data, as: UTF8.self)
        }

        init(_ context: ModelContext) throws {
            current = context.currentMessage.text
            history = context.history.map(\.text)
            roles = context.history.map { $0.role.rawValue }
            envelope = try context.reviewableText()
        }
    }

    private func model(_ route: Route, service: AidesService, owner: UUID) async throws -> ModelProfile {
        let id: UUID
        switch route {
        case .subscription:
            let plan = try await SubscriptionBudgetTests.authorize(service, device: owner)
            id = try #require(plan.connectionID)
        case .api:
            let state = try await service.saveCloudKey(.init(apiKey: "demo-key", replace: false),
                                                       method: .openAIKey, deviceID: owner)
            id = try #require(state.cloudConnections?.first { $0.method == .openAIKey }?.id)
        case .local:
            let local = ModelProfile(name: "Local", kind: .mock, endpoint: "", model: "context-fixture")
            try await service.store.update { state in
                state.app.models = [local]
                state.revise()
            }
            return local
        }
        let enabled = try await service.enableCloudConnection(id, deviceID: owner)
        return try #require(enabled.chatModels.first { $0.connectionID == id })
    }

    @Test(arguments: Route.allCases)
    func ordinaryWordsSurviveUntilTheUserExcludesThePair(_ transport: Route) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try AidesServer.Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path,
                                                     "AIDES_MODEL_CACHE_DIR": root.appending(path: "cache").path])
        let offline = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
                                  exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
        let service = try await SubscriptionBudgetTests.subscriptionHost(host, jobClient: offline) { #","context_window":32768"# }
        let owner = try await service.pair(code: host.createInvite(), name: "Host").deviceID
        let peer = try await service.pair(code: host.createInvite(), name: "Peer").deviceID
        let profile = try await model(transport, service: service, owner: owner)
        let chat = UUID()
        let state = try await service.createChat(
            .init(title: "Lexicon", role: .task, projectID: nil, areaID: nil, id: chat), deviceID: peer)
        let route = try #require(ChatModelRoute(profile, in: state))
        try #require(state.inputPolicyVersion == AppState.currentInputPolicy)
        let cloud = transport != .local
        let term = "病历：medical history。给词汇卡 Orchid17 排版，请保留标点。"
        #expect(ModelContent.classify(term) == .ordinary)
        #expect(ModelContent.classify(term, inherited: .sensitive) == .sensitive)
        let ordinary = "List two shapes. Cedar42"
        let again = "Repeat the previous answer."
        let firstAnswer = "Raven89 病历：medical history。"
        let shapes = "Square and circle. Pine57"
        func message(_ text: String, approved: Bool, selection: TurnSelection? = nil) -> NewMessage {
            NewMessage(inputPolicyVersion: AppState.currentInputPolicy, text: text, modelID: profile.id,
                approveCloud: approved, cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                toolkitResourceID: nil, toolkitMailAccountID: nil, selection: selection, expectedRoute: route, requestID: UUID())
        }

        // An actual identity value stays protected regardless of its topic.
        // Credentials remain forbidden even on the mock local route.
        var old = message(term, approved: cloud)
        old.inputPolicyVersion = 1
        var rejected = [old, message(term + " password=fixture-only", approved: cloud)]
        if cloud {
            rejected += [message(term, approved: false), message(term + " SSN: 000-00-0000", approved: true)]
            let blocked = try await service.store.update { current -> TurnSelection in
                var note = ContextNote(scope: .chat(chat), topic: "diagnosis", value: "WithheldMeadow51 证件号：TESTQXZ999")
                note.eligible = true
                try current.editMemory(.init(current.memorySettings.revision, .save(note)), device: owner)
                let saved = try #require(current.context.notes[note.id])
                try #require(saved.eligible && saved.modelContentLevel == .sensitive)
                var pick = TurnSelection(revision: current.memorySettings.revision)
                pick.modelID = route.modelID
                pick.connectionID = route.connectionID
                pick.credentialRevision = route.credentialRevision
                pick.preferenceRevision = current.app.settings.preferenceRevision
                pick.approved = [note.id]
                return pick
            }
            rejected.append(message(term, approved: true, selection: blocked))
        }
        for draft in rejected {
            await #expect(throws: Abort.self) { _ = try await service.message(in: chat, input: draft, deviceID: peer) }
        }
        let before = await service.store.snapshot()
        try #require(before.runs.isEmpty && before.context.calls.isEmpty)
        #expect(before.app.chats.first { $0.id == chat }?.messages.isEmpty == true)

        func send(_ input: NewMessage, answer: String, in destination: UUID) async throws -> [Frame] {
            _ = try await service.message(in: destination, input: input, deviceID: peer)
            let claim = try #require(try await service.store.claimQueuedReply())
            let received = Mutex<[Frame]>([])
            @Sendable func respond(_ frame: Frame) -> String {
                let count = received.withLock { $0.append(frame); return $0.count }
                if count == 1 && input.selection?.lookup == true { return #"{"action":"answer"}"# }
                return answer
            }
            @Sendable func encoded(_ request: URLRequest, stream: Bool) throws -> Data {
                let reply = respond(try Frame(request))
                let result: [String: Any] = ["status": "completed", "output": [
                    ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": reply]]]
                ], "usage": ["input_tokens": 24, "output_tokens": 8]]
                if stream {
                    let event: [String: Any] = ["type": "response.completed", "response": result]
                    return Data("data: ".utf8) + (try JSONSerialization.data(withJSONObject: event))
                }
                return try JSONSerialization.data(withJSONObject: result)
            }
            let client = ModelClient(exchange: { outbound in
                try #require(transport == .api)
                return HTTPPayload(statusCode: 200, body: try encoded(outbound, stream: false))
            }, exchangeLines: { outbound, emit in
                try #require(transport == .subscription)
                let event = try encoded(outbound, stream: true)
                try await emit(event)
                return event.count
            })
            let gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT,
                                       localModels: service.localModels, client: client)
            let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                registry: ComponentRegistry(workspace: host.directory), useLoop: true)
            let outcome = await ModelClient.$stubReceiver.withValue({ request in
                try #require(transport == .local)
                return ModelOutput(text: respond(try Frame(request.context)), inputTokens: 24, outputTokens: 8)
            }) { await runtime.run() }
            try #require(outcome == .completed)
            let frames = received.withLock { $0 }
            let lookup = input.selection?.lookup == true
            try #require(frames.count == (lookup ? 2 : 1))
            for frame in frames {
                #expect(frame.current.utf8.elementsEqual(input.text.utf8))
                #expect(!frame.envelope.contains("WithheldMeadow51"))
            }
            let done = await service.store.snapshot()
            let pin = try #require(done.context.requests[claim.run.id])
            #expect(pin.sensitiveReply == nil && pin.modelID == profile.id && claim.run.approvedCloud == cloud)
            let calls = done.context.calls.values.filter { $0.taskID == claim.run.id }
            #expect(calls.count == frames.count && calls.allSatisfy {
                $0.modelID == profile.id && $0.dispatchedAt != nil && $0.receivedAt != nil
            })
            #expect(calls.filter { $0.purpose == .reply }.count == 1)
            #expect(calls.filter { $0.purpose == .lookup }.count == (lookup ? 1 : 0))
            let thread = try #require(done.app.chats.first { $0.id == destination })
            #expect(thread.messages.first { $0.id == claim.origin }?.text == input.text)
            #expect(thread.messages.first { $0.id == claim.run.id }?.text == answer)
            return frames
        }

        let first = try await send(message(term, approved: cloud), answer: firstAnswer, in: chat)
        #expect(first[0].history.isEmpty)
        let second = try await send(message(ordinary, approved: cloud), answer: shapes, in: chat)
        #expect(second[0].roles == ["user", "assistant"] && second[0].history == [term, firstAnswer])
        try await service.store.update { current in
            let thread = try #require(current.app.chats.first { $0.id == chat })
            let origin = try #require(thread.messages.first { $0.text == term && $0.role == .user })
            try current.editMemory(.init(current.memorySettings.revision, .exclude(origin.id, true)), device: owner)
        }
        let third = try await send(message(again, approved: cloud), answer: "Two.", in: chat)
        #expect(third[0].roles == ["user", "assistant"] && third[0].history == [ordinary, shapes])
        #expect(!third[0].envelope.contains("Orchid17") && !third[0].envelope.contains("Raven89"))

        // A separate chat now has an eligible workspace target. The original
        // new input must survive both the planner and the answer dispatch.
        let other = UUID()
        _ = try await service.createChat(
            .init(title: "Glossary", role: .task, projectID: nil, areaID: nil, id: other), deviceID: peer)
        let live = await service.store.snapshot()
        var choice = TurnSelection(revision: live.contextRevision ?? 0)
        choice.modelID = route.modelID
        choice.connectionID = route.connectionID
        choice.credentialRevision = route.credentialRevision
        choice.preferenceRevision = live.app.settings.preferenceRevision
        choice.lookup = true
        let question = message("Format the term patient history as a heading.", approved: cloud, selection: choice)
        let planned = try await send(question, answer: "Glossary entry.", in: other)
        #expect(planned[0].envelope.contains("search_workspace(query)"))
        for frame in planned {
            #expect(frame.history.isEmpty && !frame.envelope.contains("Orchid17") && !frame.envelope.contains("Raven89"))
        }
    }
}
#endif
