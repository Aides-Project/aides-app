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
        let ordinary = try await chat.reply(Self.turns[3].0, answer: "Please select a source.")
        #expect(ordinary.plan.trace.sources.isEmpty)
        #expect(try !ordinary.plan.input.reviewableText().contains("BL78"))

        // Only the explicit local proposal supplies search text. It can
        // read the independent note, never the file behind the old turn.
        var selection = TurnSelection(revision: await f.service.store.snapshot().contextRevision ?? 0)
        selection.modelID = f.model.id
        selection.lookup = true
        let claim = try await chat.submit(Self.turns[3].0, selection: selection)
        let state = await f.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        var session = try await TurnSession(pin, latest: fixedState(state), work: claim.run, model: f.model,
                                            registry: chat.registry, base: base)
        let menu = try session.plan(.lookup, model: f.model)
        #expect(try menu.input.reviewableText().contains("search_memory"))
        let read = #"{"requests":[{"op":"search_memory","query":"canal map wash"}]}"#
        let result = try await session.evaluate(read, latest: fixedState(state))
        try #require(result.gained && result.verified == 1)
        let plan = try session.plan(.reply, model: f.model)
        let citation = try #require(plan.trace.sources.first { $0.kind == .memory && $0.location.id == note.id })
        let after = try plan.input.reviewableText()
        #expect(after.contains("RH41") && after.contains("BL78") && !after.contains("DG32"))
        #expect(plan.input.attachments.isEmpty && plan.verifiedIDs == [note.id])
        #expect(!plan.input.history.contains { $0.sourceMessageID == source.claim.run.id })
        try await chat.complete(claim, plan, answer: "Received.")
        let reopened = try await AidesService(host: f.service.host)
        let saved = await reopened.store.snapshot()
        guard case let .text(text) = try saved.citation(claim.run.id, key: citation.id) else {
            Issue.record("Expected the independent note")
            return
        }
        #expect(text == note.value)
        try await reopened.store.update {
            try $0.editMemory(.init($0.contextRevision ?? 0, .forget(note.id)), device: f.peer)
        }
        let retired = await reopened.store.snapshot()
        #expect(throws: (any Error).self) { try retired.citation(claim.run.id, key: citation.id) }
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
        // Restoring a source cannot heal the two intervening copy gaps.
        // Even an exact request in prose is not a one-turn source selection.
        let question = "回看最初的泳池原话。"
        let fresh = try await chat.reply(question, answer: "OK.")
        let automatic = Set(fresh.plan.input.history.compactMap(\.sourceMessageID))
        #expect(automatic.isDisjoint(with: old + [original.claim.origin, original.claim.run.id]))
        #expect(fresh.plan.trace.sources.isEmpty)
        #expect(automatic.contains(independent.claim.origin))

        var selection = TurnSelection(revision: await f.service.store.snapshot().contextRevision ?? 0)
        selection.modelID = f.model.id
        selection.reference = original.claim.origin
        let picked = try await chat.reply(question, peer: true, selection: selection, answer: "OK.")
        let ref = try #require(picked.plan.trace.sources.first { $0.kind == .reference })
        #expect(ref.location.id == original.claim.origin && picked.plan.trace.restricted)
        #expect(picked.plan.input.blocks.contains { $0.citation == ref.id && $0.text == original.plan.input.currentMessage.text })
        #expect(Set(picked.plan.input.history.compactMap(\.sourceMessageID)).isDisjoint(with: old))
        let reopened = try await AidesService(host: f.service.host)
        let restored = await reopened.store.snapshot()
        guard case let .text(text) = try restored.citation(picked.claim.run.id, key: ref.id) else {
            Issue.record("Expected the one explicitly selected original")
            return
        }
        #expect(text == original.plan.input.currentMessage.text)
        #expect(old.allSatisfy { !restored.permitsEcho($0) })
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

    @Test func copiesRequireAllOriginalsAndCannotBeReopenedFromSearchAfterExclusion() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let first = try await chat.reply("The workshop room is JM620.", answer: "Noted.")
        let second = try await chat.reply("The lecture room is XR735.", answer: "Understood.")
        let copy = try await chat.reply("请列出房间。", answer: "Workshop JM620. Lecture XR735.")
        let repeatCopy = try await chat.reply("Repeat the workshop room.", answer: "Use JM620.")
        let task = copy.claim.run.id
        let latest = repeatCopy.claim.run.id
        let snapshot = await f.service.store.snapshot()
        let links = try #require(snapshot.context.requests[task]?.echoOrigins)
        #expect(Set(links) == [first.claim.run.id, second.claim.run.id])
        #expect(snapshot.context.requests[latest]?.echoOrigins == [task])
        try #require(snapshot.permitsEcho(latest))
        for change in 0...4 {
            var incomplete = snapshot
            switch change {
            case 0: incomplete.context.requests[task]?.echoOrigins = nil
            case 1: incomplete.context.requests[task]?.echoOrigins = [second.claim.run.id]
            case 2: incomplete.context.requests[task]?.echoDigest = nil
            case 3: incomplete.context.requests[first.claim.run.id] = nil
            default: incomplete.context.traces[first.claim.run.id] = nil
            }
            #expect(!incomplete.permitsEcho(task))
            #expect(!incomplete.permitsEcho(latest))
        }
        let gateway = OperationGateway(registry: chat.registry)
        let caller = WorkspaceCaller.page(device: f.peer, draft: OptionsRequest(f.chat))
        let query = WorkspaceSearchRequest(workspace: try #require(snapshot.workspaceID), draft: OptionsRequest(f.chat),
                                           query: "JM620", area: nil, kind: .message)
        let before = try await gateway.searchWorkspace(query, caller: caller, in: snapshot)
        let previous = try #require(before.hits.first { $0.source.id == latest }?.source)
        try await exclude(first.claim.origin, in: f)
        let denied = await f.service.store.snapshot()
        let after = try await gateway.searchWorkspace(query, caller: caller, in: denied)
        #expect(!after.hits.contains { $0.excerpt.contains("JM620") })
        await #expect(throws: (any Error).self) { try await gateway.readWorkspace(previous, caller: caller, in: denied) }
        #expect(MemoryWorkspaceAdapter.canReference(first.claim.origin, in: denied))
    }

    @Test func wideCompilationIsNotReplayedWithAnIncompleteSourceList() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let codes = (1...9).map { "EF\(400 + $0)" }
        for code in codes { try await chat.reply("New room \(code).", answer: "OK.") }
        let list = try await chat.reply("List those rooms.", answer: codes.joined(separator: ", "))
        try #require(codes.allSatisfy { code in list.plan.input.history.contains { $0.text.contains(code) } })
        let state = await f.service.store.snapshot()
        #expect(state.context.traces[list.claim.run.id]?.restricted == true)
        #expect(state.context.requests[list.claim.run.id]?.echoOrigins == nil)
        let next = try await chat.reply("Continue.", peer: true, answer: "Clarify the list.")
        #expect(!next.plan.input.history.contains { $0.sourceMessageID == list.claim.run.id })
    }
}
