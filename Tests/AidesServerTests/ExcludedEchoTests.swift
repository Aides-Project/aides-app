import AidesCore
@testable import AidesExecution
import Foundation
import Synchronization
import Testing
@testable import AidesServer

struct ExcludedEchoTests {
    // Only the first user and the second assistant mention RH41. The third
    // exchange saw both, but neither its question nor its answer repeats them.
    private static let turns = [
        ("The canal map wash is RH41, from batch DG32.", "Noted for proof VT69."),
        ("Which wash did I choose for the canal map?", "The proof uses RH41."),
        ("The west ferry leaves from pier KK81.", "The bus stop there is YG72."),
        ("What is the canal map wash?", "Awaiting review.")
    ]

    private func exclude(_ id: UUID, in f: OperationFixture) async throws {
        try await f.service.store.update { state in
            try state.editMemory(.init(state.contextRevision ?? 0, .exclude(id, true)), device: f.peer)
        }
    }

    private func checkFinal(_ text: String, excluded: Bool) {
        #expect(text.contains("DG32") == !excluded)
        #expect(text.contains("VT69") == !excluded)
        #expect(text.contains("RH41") == !excluded)
        #expect(text.contains("KK81") && text.contains("YG72"))
    }

    @Test(arguments: [false, true])
    func ordinaryLocalEcho(excluded: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        func run(_ index: Int) async throws -> DispatchPolicy {
            let (question, answer) = Self.turns[index]
            return try await chat.reply(question, peer: index == 1, answer: answer)
        }
        let source = try await run(0)
        let echo = try await run(1)
        try #require(echo.plan.input.history.contains {
            $0.sourceMessageID == source.claim.origin && $0.text.contains("RH41")
        })
        let unrelated = try await run(2)
        try #require(unrelated.plan.input.history.contains {
            $0.sourceMessageID == echo.claim.run.id && $0.text.contains("RH41")
        })
        if excluded { try await exclude(source.claim.origin, in: f) }
        let final = try await run(3)
        checkFinal(try final.plan.input.reviewableText(), excluded: excluded)
        if excluded {
            #expect(!final.plan.input.history.contains {
                $0.sourceMessageID == echo.claim.run.id && $0.text.contains("RH41")
            })
        }
    }

    @Test(arguments: [false, true])
    func ordinaryEchoOnSameCloudRoute(excluded: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let registry = ComponentRegistry(workspace: service.host.directory)
        let connection = CloudConnection(method: .openAIKey, isEnabled: true, modelCount: 1, credentialRevision: 1)
        let model = ModelProfile(name: "Cloud", kind: .openAI, endpoint: "", model: "fixture",
                                 hasCredential: true, connectionID: connection.id)
        try await service.store.update { state in
            state.app.models.append(model)
            state.app.cloudConnections = [connection]
        }
        let start = await service.store.snapshot()
        let key = try start.keyFiles(for: connection).id(for: model)
        try service.host.saveAPIKey("fixture-only", for: key)
        let route = try #require(ChatModelRoute(model, in: start.app))
        let bodies = Mutex<[String]>([])
        let client = ModelClient(exchange: { outbound in
            let body = String(decoding: try #require(outbound.httpBody), as: UTF8.self)
            let index = bodies.withLock { $0.append(body); return $0.count - 1 }
            try #require(Self.turns.indices.contains(index))
            let answer = Self.turns[index].1
            let json = #"{"status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"\#(answer)"}]}],"usage":{"input_tokens":21,"output_tokens":4}}"#
            return HTTPPayload(statusCode: 200, body: Data(json.utf8))
        }, exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: client)
        var origins = [UUID]()
        for (index, turn) in Self.turns.enumerated() {
            if excluded && index == 3 { try await exclude(try #require(origins.first), in: f) }
            let input = NewMessage(text: turn.0, modelID: model.id, approveCloud: true, cloudPreferenceRevision: nil,
                computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil,
                selection: nil, expectedRoute: route)
            _ = try await service.message(in: f.chat.id, input: input, deviceID: index == 1 ? f.peer : f.owner)
            let claim = try #require(try await service.store.claimQueuedReply())
            origins.append(claim.origin)
            let status = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                            registry: registry, useLoop: true).run()
            try #require(status == .completed)
        }
        let sent = bodies.withLock { $0 }
        try #require(sent.count == Self.turns.count)
        try #require(sent[1].contains("RH41") && sent[2].contains("The proof uses RH41"))
        checkFinal(sent[3], excluded: excluded)
    }

    @Test func oneTurnFileAndIndependentlyConfirmedNote() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let file = ChatFileAttachment(name: "proof.txt", text: "The canal map wash is RH41, from batch DG32.")
        let source = try await chat.reply("Which wash is listed in the attachment?", file: file, answer: "The proof uses RH41.")
        try #require(source.plan.trace.restricted && !source.plan.input.attachments.isEmpty)
        try #require(try source.plan.input.reviewableText().contains("DG32"))
        let next = try await chat.reply(Self.turns[3].0, peer: true, answer: "Please supply the source.")
        let before = try next.plan.input.reviewableText()
        #expect(!before.contains("RH41") && !before.contains("DG32"))
        try await exclude(source.claim.origin, in: f)
        let note = ContextNote(scope: .project(f.project.id), topic: "Canal map wash",
                               value: "The canal map wash is RH41. Independent copy BL78.")
        try await f.service.store.update { state in
            try state.editMemory(.init(state.contextRevision ?? 0, .save(note)), device: f.peer)
        }
        let saved = try await chat.reply(Self.turns[3].0, answer: "Received.")
        #expect(saved.plan.trace.sources.contains { $0.kind == .memory && $0.location.id == note.id })
        let after = try saved.plan.input.reviewableText()
        #expect(after.contains("RH41") && after.contains("BL78") && !after.contains("DG32"))
        #expect(!saved.plan.input.history.contains { $0.sourceMessageID == source.claim.run.id })
    }

    @Test func repeatedRepliesDoNotReviveWithARestoredSource() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let original = try await chat.reply("The locker at the pool is JH-827.", answer: "收到。")
        let first = try await chat.reply("泳池的柜子是哪一个？", peer: true, answer: "泳池用 JH-827。")
        let second = try await chat.reply("Repeat that locker number.", answer: "Use JH-827 again.")
        let independent = try await chat.reply("另一件事。剧场的座位是 JH-827。", answer: "剧场座位也是 JH-827。")
        let old = [first.claim.run.id, second.claim.run.id]
        try #require(old.allSatisfy { id in independent.plan.input.history.contains { $0.sourceMessageID == id } })
        try await exclude(original.claim.origin, in: f)
        let pending = try await chat.submit("Which locker did we choose?", peer: true)
        let snapshot = await f.service.store.snapshot()
        #expect(snapshot.memorySettings.excluded == [original.claim.origin])
        var state = try AppJSON.decoder().decode(ServerState.self, from: snapshot.workspaceSnapshot())
        try state.restoreRows(snapshot.workspaceRows())
        func visible(_ state: ServerState) throws -> Set<UUID> {
            let input = try ChatContextPreparation.prepare(work: pending.run, model: f.model, snapshot: state)
            return Set(input.history.compactMap(\.sourceMessageID))
        }
        let allowed = try visible(state)
        #expect(allowed.isDisjoint(with: old))
        #expect(allowed.contains(independent.claim.origin) && allowed.contains(independent.claim.run.id))
        try state.editMemory(.init(state.contextRevision ?? 0, .exclude(original.claim.origin, false)), device: f.owner)
        #expect(try visible(state) == allowed)
        try await f.service.store.update { current in
            try current.editMemory(.init(current.contextRevision ?? 0, .exclude(original.claim.origin, false)), device: f.owner)
        }
        let plan = try await chat.plan(pending)
        try await chat.complete(pending, plan, answer: "Please clarify.")
        let fresh = try await chat.reply("请说说之前的泳池安排。", answer: "OK.")
        let restored = Set(fresh.plan.input.history.compactMap(\.sourceMessageID))
        #expect(restored.contains(original.claim.origin))
        #expect(restored.isDisjoint(with: old))
    }

    @Test(arguments: ["午间紫色珊瑚展区", "Copper Meadow Gallery"])
    func proseRepeatedFromAnAssistantReply(label: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let source = try await chat.reply("Suggest a name for the hall.", answer: label)
        let echo = try await chat.reply("请重复一遍建议的名字。", peer: true, answer: "Suggested name: \(label).")
        try #require(try echo.plan.input.reviewableText().contains(label))
        try await exclude(source.claim.origin, in: f)
        let current = try await chat.reply("What was the hall name?", answer: "Unknown.")
        #expect(try !current.plan.input.reviewableText().contains(label))
    }
}
