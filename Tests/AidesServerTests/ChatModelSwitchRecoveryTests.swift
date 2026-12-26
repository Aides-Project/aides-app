import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct ChatModelSwitchRecoveryTests {
    /// The provider finishes a cancelled request only after a different paired
    /// client has selected another model and resubmitted the same question.
    @Test(.timeLimit(.minutes(1)))
    func lateProposalAndRedeliveryCannotReplaceTheNewModel() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "store").path,
                                          "AIDES_MODEL_CACHE_DIR": root.appending(path: "weights").path])
        let service = try await AidesService(host: host, cloudCatalog: { _, _ in [.init(id: "gpt-test", name: "Fixture")] })
        let sender = try await service.pair(code: host.createInvite(), name: "Sender").deviceID
        let peer = try await service.pair(code: host.createInvite(), name: "Peer").deviceID
        let library = try await ReviewTestLibrary(root: root, store: service.store).library
        let saved = try await service.saveCloudKey(.init(apiKey: "fixture-key", replace: false),
                                                   method: .openAIKey, deviceID: sender)
        let key = try #require(saved.cloudConnections?.first?.id)
        let enabled = try await service.enableCloudConnection(key, deviceID: sender)
        let local = try #require(enabled.chatModels.first { $0.kind == .mlx && $0.canRun })
        let remote = try #require(enabled.chatModels.first { $0.kind == .openAI })
        let route = try #require(ChatModelRoute(remote, in: enabled))
        let chat = Chat(title: "Switch", role: .task)
        try await service.store.update { state in state.app.chats = [chat] }
        let question = "Show a LaTeX formula for the sum of 20 and 30."
        @Sendable func input(_ model: ModelProfile) -> NewMessage {
            NewMessage(text: question, modelID: model.id, approveCloud: !model.kind.isLocal,
                       cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                       toolkitResourceID: nil, toolkitMailAccountID: nil,
                       expectedRoute: ChatModelRoute(model, in: enabled))
        }
        _ = try await service.message(in: chat.id, input: input(local), deviceID: sender)
        let first = try #require(try await service.store.claimQueuedReply())
        let notifications = ReplyNotifications()
        @Sendable func header(_ text: String) throws -> String {
            String(try #require(text.split(separator: "\n").first { $0.hasPrefix("AIDES-PRESENTATION/") }))
        }
        let client = ModelClient(exchange: { request in
            let data = try #require(request.httpBody)
            let wire = String(decoding: data, as: UTF8.self)
            #expect(!wire.contains("OLD-PROPOSAL"))
            let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let token = try header(try #require(body["instructions"] as? String))
            let text = token + "\n" + #"{"summary":"Total 50","blocks":[{"kind":"math","text":"20+30=50"}]}"#
            let response: [String: Any] = ["status": "completed", "output": [
                ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": text]]]
            ], "usage": ["input_tokens": 9, "output_tokens": 3]]
            return HTTPPayload(statusCode: 200, body: try JSONSerialization.data(withJSONObject: response))
        }, exchangeLines: { _, _ in throw ModelExecutionError.unavailable }, localGenerate: { request, _, emit in
            let token = try header(request.context.applicationInstructions)
            let text = token + "\n" + #"{"summary":"OLD-PROPOSAL","blocks":[{"kind":"math","text":"0"}]}"#
            await emit(String(text.prefix(15)))
            #expect(try await notifications.preview(after: UUID(), byteCount: 0).preview == nil)
            _ = try await service.cancelTask(first.run.id, deviceID: peer)
            _ = try await service.selectChatModel(remote.id, in: chat.id, deviceID: peer,
                                                  expecting: route, previous: local.id)
            _ = try await service.message(in: chat.id, input: input(remote), deviceID: peer)
            await emit(String(text.dropFirst(15)))
            #expect(try await notifications.preview(after: UUID(), byteCount: 0).preview == nil)
            return ModelOutput(text: text, inputTokens: 11, outputTokens: 4)
        })
        let gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: library, client: client)
        func run(_ claim: ClaimedReply) async -> WorkStatus {
            await AgentRuntime(claim, gateway: gateway, notifications: notifications,
                               registry: ComponentRegistry(workspace: host.directory)).run()
        }
        #expect(await run(first) == .cancelled)
        let second = try #require(try await service.store.claimQueuedReply())
        #expect(second.run.modelID == remote.id)
        #expect(await run(second) == .completed)
        let state = await service.store.snapshot()
        let call = try #require(state.context.calls.first { $0.value.taskID == first.run.id })
        let replay = CallResult(id: call.key, output: ModelOutput(text: "OLD-PROPOSAL", inputTokens: 11, outputTokens: 4))
        await #expect(throws: ObsoleteAttempt.self) {
            try await service.store.update { current in
                try current.completeReply(first, model: local, result: replay, trace: .init())
            }
        }
        try await service.store.update { current in
            let recorded = current.receive(replay, for: first.owner)
            #expect(!recorded)
        }
        let after = try #require(try StateStore<ServerState>.readExisting(directory: host.directory))
        #expect(after.app.chats[0].modelID == remote.id)
        #expect(after.app.chats[0].messages.map(\.id) == [first.origin, second.origin, second.run.id])
        #expect(after.app.chats[0].messages.map(\.text) == [question, question, "Total 50"])
        #expect(after.app.chats[0].messages.last?.presentation?.blocks.map(\.kind) == ["math"])
        #expect(after.app.metrics.requests == 2)
        #expect(after.app.metrics.inputTokens == 20 && after.app.metrics.outputTokens == 7)
        #expect(after.context.traces[first.run.id] == nil)
        #expect(after.context.traces[second.run.id]?.calls == 1)
    }
}
