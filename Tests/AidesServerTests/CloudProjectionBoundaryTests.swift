import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// Use the admitted route and the provider's serialized HTTP body. Both
/// exchanges are replaced, and the only component operation is local storage.
struct CloudProjectionBoundaryTests {
    private func switchToCloud(_ f: OperationFixture) async throws -> ChatModelRoute {
        let connection = CloudConnection(method: .openAIKey, isEnabled: true, modelCount: 1, credentialRevision: 1)
        let model = ModelProfile(name: "Synthetic", kind: .openAI, endpoint: "", model: "fixture",
                                 hasCredential: true, connectionID: connection.id)
        try await f.service.store.update { state in
            state.app.models.append(model)
            state.app.cloudConnections = [connection]
            state.revise()
        }
        let state = await f.service.store.snapshot()
        let key = try state.keyFiles(for: connection).id(for: model)
        try f.service.host.saveAPIKey("isolated-provider-key", for: key)
        _ = try await f.service.selectChatModel(model.id, in: f.chat.id, deviceID: f.peer)
        return try #require(ChatModelRoute(model, in: state.app))
    }

    private func send(_ question: String, from f: OperationFixture, to route: ChatModelRoute,
                      approved: [UUID] = [], method: UUID? = nil, lookup: Bool = false,
                      revoke: UUID? = nil) async throws -> [String] {
        let service = f.service
        let start = await service.store.snapshot()
        var selection = TurnSelection(revision: try #require(start.contextRevision))
        selection.modelID = route.modelID
        selection.connectionID = route.connectionID
        selection.credentialRevision = route.credentialRevision
        selection.preferenceRevision = start.app.settings.preferenceRevision
        selection.approved = approved
        selection.lookup = lookup
        selection.skill = method
        let input = NewMessage(text: question, modelID: route.modelID, approveCloud: true,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil,
            selection: approved.isEmpty && !lookup ? nil : selection, expectedRoute: route)
        _ = try await service.message(in: f.chat.id, input: input, deviceID: f.peer)
        if let revoke {
            try await service.store.update { state in
                let index = try #require(state.bindings?.firstIndex { $0.id == revoke })
                state.bindings?[index].eligible = false
                state.revise()
            }
        }
        let claim = try #require(try await service.store.claimQueuedReply())
        let bodies = Mutex<[String]>([])
        let client = ModelClient(exchange: { request in
            let bytes = try #require(request.httpBody)
            let wire = String(decoding: bytes, as: UTF8.self)
            let n = bodies.withLock { $0.append(wire); return $0.count }
            #expect(try JSONSerialization.jsonObject(with: bytes) is [String: Any])
            let hidden = ["isolated-provider-key", "SECRET-FIELD", "LOCAL-ONLY", "Use the original catalog.",
                          f.owner.uuidString, f.peer.uuidString, f.chat.id.uuidString, f.root.path]
            #expect(!hidden.contains { wire.contains($0) })
            let text: String
            if lookup && n == 1 {
                let handle = try #require(wire.firstMatch(of: /o1-[0-9a-fA-F]{8}/)?.output)
                text = #"{"requests":[{"op":"read_operation","handle":"\#(handle)","input":{"limit":1}}]}"#
            } else if lookup && n == 2 {
                text = #"{"action":"answer"}"#
            } else { text = "Public response GW76." }
            let stub: [String: Any] = ["status": "completed", "output": [
                ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": text]]]
            ], "usage": ["input_tokens": 27, "output_tokens": 4]]
            return HTTPPayload(statusCode: 200, body: try JSONSerialization.data(withJSONObject: stub))
        }, exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: client)
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
            registry: ComponentRegistry(workspace: service.host.directory), useLoop: true)
        let status = await runtime.run()
        let sent = bodies.withLock { $0 }
        let finish = await service.store.snapshot()
        let calls = finish.context.calls.values.filter { $0.taskID == claim.run.id && $0.dispatchedAt != nil }
        #expect(calls.count == sent.count && calls.allSatisfy { $0.receivedAt != nil })
        #expect(status == (revoke == nil ? .completed : .waiting))
        return sent
    }

    @Test func ordinaryCloudTurnsDoNotInheritLocalDecisionsOrSummaries() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let decision = try await chat.reply("Remember our mosaic trim is LOCAL-ONLY-Ruby.", answer: "LOCAL-ONLY-Jade.")
        let change = try await chat.reply("更正，镶嵌画饰边改为 LOCAL-ONLY-Blue。", answer: "LOCAL-ONLY-Reply.")
        let rule = try await f.service.store.update { state -> UUID in
            var note = try #require(state.context.notes[decision.claim.run.id])
            try #require(note.automatic && note.status == .candidate)
            note.status = .confirmed
            note.eligible = true
            try state.editMemory(.init(state.contextRevision ?? 0, .save(note)), device: f.owner)
            #expect(state.context.notes[note.id]?.eligible == false)
            // Model a staged legacy summary that outlives this local turn.
            state.context.summaries[change.claim.run.id] = .init(chatID: f.chat.id, user: change.claim.origin,
                reply: change.claim.run.id, excerpt: "Mosaic trim LOCAL-ONLY-Summary", revision: state.app.revision)
            var shared = ContextNote(scope: .project(f.project.id), type: .instruction, value: "Use heading PUBLIC-Slate.")
            shared.eligible = true
            try state.editMemory(.init(state.contextRevision ?? 0, .save(shared)), device: f.owner)
            return shared.id
        }
        let route = try await switchToCloud(f)
        let first = try await send("What was the mosaic trim? Draft PJ34.", from: f, to: route)
        try #require(first.count == 1)
        #expect(first[0].contains("PJ34") && !first[0].contains("PUBLIC-Slate"))
        let next = try await send("Summarize the mosaic draft with a heading.", from: f, to: route, approved: [rule])
        try #require(next.count == 1)
        #expect(next[0].contains("PUBLIC-Slate") && next[0].contains("PJ34") && next[0].contains("GW76"))
    }

    @Test(arguments: ["method", "data", "withdraw"])
    func aSkillAndItsStorageAreSeparateOutboundChoices(_ mode: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await AgentScaleTests().install(1, enabled: 1, perPackage: 1, on: f, guidance: "METHOD-JUNIPER.", paged: true)
        let (skill, connector) = try await f.service.store.update { state -> (UUID, UUID) in
            let skill = try #require(state.bindings?.firstIndex { $0.kind == .skill })
            let data = try #require(state.bindings?.firstIndex { $0.kind == .connector })
            state.bindings?[skill].eligible = true
            state.bindings?[data].eligible = true
            let set = try #require(state.components.datasets.keys.first)
            state.components.datasets[set]?.records["rows"] = [
                .object(["id": .string("one"), "title": .string("ROW-HAZEL"), "token": .string("SECRET-FIELD")])]
            state.revise()
            return (try #require(state.bindings?[skill].id), try #require(state.bindings?[data].id))
        }
        let route = try await switchToCloud(f)
        if mode == "method" {
            let sent = try await send("Explain the Reading guide.", from: f, to: route, approved: [skill], method: skill)
            try #require(sent.count == 1)
            #expect(sent[0].contains("METHOD-JUNIPER") && !sent[0].contains("ROW-HAZEL"))
            return
        }
        let sent = try await send("Check Catalog 0. Read the first row.", from: f, to: route,
                                  approved: [connector], lookup: true, revoke: mode == "withdraw" ? connector : nil)
        if mode == "withdraw" {
            #expect(sent.isEmpty)
            return
        }
        try #require(sent.count == 3)
        #expect(!sent.contains { $0.contains("METHOD-JUNIPER") })
        #expect(!sent[0].contains("ROW-HAZEL"))
        #expect(sent[1].contains("ROW-HAZEL") && sent[2].contains("ROW-HAZEL"))
    }
}
