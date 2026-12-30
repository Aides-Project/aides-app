#if DEBUG
import AidesCore
@testable import AidesExecution
import Foundation
import Synchronization
import Testing
@testable import AidesServer

struct DictionaryChatTests {
    /// Deliberately use unrelated package and connector IDs. Only the
    /// validated host profile should determine the result's handling.
    private func archive() throws -> LocalImport {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/ComponentContract")
        func fixture(_ file: String, _ name: String) throws -> CJ {
            let data = try Data(contentsOf: root.appending(path: file + ".json"))
            let rows = try JSONDecoder().decode([CJ].self, from: data)
            return try #require(rows.first { $0["name"] == .string(name) })
        }
        let base = try fixture("chat-summary", "storage-list-inferred-row")
        var files = try #require(base["files"]?.objectValue)
        let apple = try fixture("apple", "apple.dictionary.lookup")
        let connector = try #require(apple["connector"])
        files["connector/local.json"] = connector
        var view = try #require(files["views/panel.json"]?.objectValue)
        view["chat"] = .array([.object(["mode": .string("temporary"), "connector": .string("local"),
            "operation": .string("lookup"), "layout": .string("text"),
            "fields": .array(["source", "term", "found", "definition", "truncated"].map(CJ.string))])])
        files["views/panel.json"] = .object(view)
        return LocalImport(source: "fixture", files: try files.mapValues { try JSONEncoder().encode($0) })
    }

    @Test(arguments: [false, true], [false, true])
    func definitionNeverEntersAgentEvidence(_ remote: Bool, _ cloud: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let registry = ComponentRegistry(workspace: f.service.host.directory)
        let area = try #require(f.chat.areaID)
        let package = try archive()
        let store = f.service.store
        let connection = CloudConnection(method: .openAIKey, isEnabled: true)
        let model = cloud ? ModelProfile(name: "Cloud", kind: .openAI, endpoint: "", model: "fixture",
            hasCredential: true, connectionID: connection.id) : f.model
        let binding = try await store.update { state -> ComponentBinding in
            if cloud {
                state.app.cloudConnections = [connection]
                state.app.models = [model]
            }
            try registry.install(package, state: &state)
            let key = try #require(state.installed?.values.first?.storageKey)
            state.components.areaMembers = [area: [key]]
            state.contextRevision = state.contextRevision ?? 0
            var proposed = ComponentBinding(area: area, component: key, kind: .connector, entry: "local")
            proposed.eligible = cloud
            try state.bind(proposed)
            let binding = try #require(state.bindings?.last)
            state.components.settings[binding.id] = .object([
                "operations": .array([.string("lookup")]), "resources": .array([.string("apple")]),
                "apple": .object(["profile": .string("apple.dictionary"), "actions": .array([.string("lookup")]),
                    "device": .id(remote ? f.peer : f.owner), "grant": .id(UUID()),
                    "resource": .string("synthetic-source"), "label": .string("Synthetic source"),
                    "revision": .int(binding.version), "cloud": .bool(cloud)])])
            try state.saveBinding(.object(["installation": .string(key), "area": .id(area), "entry": .string("panel"),
                "kind": .string("view"), "connector": .id(binding.id)]), registry: registry, device: f.owner)
            return binding
        }
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        var choice = TurnSelection(revision: await latest().contextRevision ?? 0)
        if cloud {
            let state = await latest()
            try f.service.host.saveAPIKey("synthetic-model-token", for: state.keyFiles(for: connection).id(for: model))
            choice.connectionID = connection.id
            choice.credentialRevision = connection.credentialRevision
        }
        choice.lookup = true
        choice.modelID = model.id
        choice.approved = [binding.id]
        let input = NewMessage(text: "Use Demo to lookup apple", modelID: model.id, approveCloud: cloud,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, selection: choice)
        _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.owner)
        let claim = try #require(try await store.claimQueuedReply())
        let task = claim.run.id
        let initial = await latest()
        let pin = try #require(initial.context.requests[task])
        let context = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: initial)
        let marker = "SYNTHETIC-VERBATIM-DEFINITION"
        let definition = marker + String(repeating: "中", count: 2500)
        let deliveries = Mutex(0)
        let delivery = ComponentDelivery(testHostHandler: { request in
            deliveries.withLock { $0 += 1 }
            #expect(!remote)
            #expect(request.target == f.owner && request.device == f.owner && request.caller == "agent")
            return .object(["source": .string("system"), "term": .string("apple"), "found": .bool(true),
                            "definition": .string(definition), "truncated": .bool(false)])
        })
        var turn = try await TurnSession(pin, latest: latest, work: claim.run, model: model, registry: registry,
            base: context, componentStore: store, componentHost: f.service.host, delivery: delivery)
        let prompt = try turn.plan(.lookup, model: model).input
        let op = try #require(turn.catalog.operations.first { $0.binding.id == binding.id && $0.id == "lookup" })
        let offers = prompt.blocks.flatMap { $0.offers ?? [] }.filter { $0.handle.hasPrefix(op.handle + "-") }
        try #require(offers.count == 1)
        let offer = try #require(offers.first)
        try #require(offer.op == "read_operation")
        let wrong = #"{"requests":[{"op":"invoke_operation","handle":"\#(offer.handle)","input":{"text":"apple"}}]}"#
        await #expect(throws: LookupFailure.self) { try await turn.evaluate(wrong, latest: latest) }
        #expect(turn.reads == 0)
        #expect(deliveries.withLock { $0 } == 0)
        let command = #"{"requests":[{"op":"\#(offer.op)","handle":"\#(offer.handle)","input":{"text":"apple"}}]}"#
        let observation = try await turn.evaluate(command, latest: latest)
        let pending = await latest()
        #expect(deliveries.withLock { $0 } == (remote ? 0 : 1))
        #expect(pending.agentReceipts(task).isEmpty)
        #expect(pending.context.appleReviews.isEmpty)
        #expect(try turn.evidence().checked(for: pin).operations.isEmpty)
        #expect(!String(decoding: try pending.workspaceSnapshot(), as: UTF8.self).contains(marker))
        #expect(try pending.workspaceRows().values.allSatisfy { !String(decoding: $0, as: UTF8.self).contains(marker) })
        if remote {
            #expect(observation.verified == 0 && observation.missing == 1)
            #expect(pending.context.pendingChatCards[task] == nil)
            return
        }
        #expect(observation.verified == 1)
        // Simulate an interrupted older host's excerpt and action in memory.
        // The legacy preview even has an internally consistent checkpoint.
        let oldRead = VerifiedEvidence.Read(operation: .read_operation, target: op.location,
            fingerprint: "old", outcome: .hit, points: [.init(op.location, definition)])
        let oldEvidence = try VerifiedEvidence(pin, consulted: [op.dependency], operations: [oldRead])
        var older = pending
        older.components.receipts[UUID()] = .object(["source":.string("agent"), "task":.id(task),
            "binding":.id(binding.id), "actionKey":.string("old"), "status":.string("excerpt"),
            "preview":.string(definition)])
        older.components.receipts[UUID()] = .object(["source":.string("agent"), "task":.id(task),
            "device":.id(f.owner), "requestDigest":.string(try older.actionStamp(pin)), "binding":.id(binding.id),
            "actionKey":.string("older"), "operation":.string("lookup"), "status":.string("ok"),
            "evidence":.string(definition), "resultDigest":.string(try TaskBasis.fingerprint(CJ.string(definition)))])
        let stale: @Sendable () async -> ServerState = { [older] in older }
        var recovered = try await TurnSession(pin, latest: stale, work: claim.run, model: model, registry: registry,
            base: context, recovering: true, componentStore: store, componentHost: f.service.host)
        await #expect(throws: CheckpointError.self) { try await recovered.restore(oldEvidence, latest: stale) }
        await #expect(throws: CheckpointError.self) { try await recovered.continueActions(latest: stale) }
        #expect(!recovered.items.contains(where: { $0.text.contains(marker) }))
        let plan = try turn.plan(.reply, model: model)
        let promptText = try plan.input.reviewableText()
        #expect(!promptText.contains(marker) && promptText.contains("System dictionary results are for local display only"))
        #expect(try !turn.plan(.lookup, model: model).input.reviewableText().contains(marker))
        let policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: registry)
        let captured = Mutex<[String]>([])
        let client = ModelClient(exchange: { request in
            let data = try #require(request.httpBody)
            captured.withLock { $0.append(String(decoding: data, as: UTF8.self)) }
            let reply = #"{"status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Synthetic reply"}]}]}"#
            return HTTPPayload(statusCode: 200, body: Data(reply.utf8))
        }, exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
        let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
            localModels: f.service.localModels, client: client)
        let answer = try await gateway.invoke(policy)
        if cloud {
            let wire = try #require(captured.withLock { $0.first })
            #expect(wire.contains("System dictionary results are for local display only"))
            #expect(!wire.contains(marker) && !wire.contains("synthetic-source"))
        }
        try await store.update { state in
            try state.completeReply(policy.claim, model: model, result: answer, trace: plan.trace)
        }
        var completed = await latest()
        #expect(completed.context.pendingChatCards[task] == nil)
        let id = try #require(completed.temporaryChatCardIDs(task: task, device: f.owner).first)
        let card = try completed.chatCard(task: task, id: id, device: f.owner)
        #expect(card.rows.first?["definition"] == .string(definition))
        #expect(card.expires != nil && card.page == nil && card.action == nil && !card.partial)
        #expect(try completed.temporaryChatCardIDs(task: task, device: f.peer).isEmpty)
        #expect(throws: (any Error).self) { try completed.chatCard(task: task, id: id, device: f.peer) }
        #expect(!String(decoding: try completed.workspaceSnapshot(), as: UTF8.self).contains(marker))
        #expect(try completed.workspaceRows().values.allSatisfy { !String(decoding: $0, as: UTF8.self).contains(marker) })
        for change in ["revoke", "unbind", "pause", "membership", "disable", "uninstall"] {
            var stale = completed
            switch change {
            case "revoke": stale.components.settings[binding.id] = nil
            case "unbind": stale.bindings?.removeAll { $0.id == binding.id }
            case "pause": stale.components.pausedAreas = [area]
            case "membership": stale.components.areaMembers = [:]
            case "disable":
                let i = try #require(stale.bindings?.firstIndex { $0.id == binding.id })
                stale.bindings?[i].enabled = false
            default: stale.installed?[binding.component] = nil
            }
            #expect(throws: (any Error).self) { try stale.chatCard(task: task, id: id, device: f.owner) }
            stale.pruneChatCards()
            #expect(stale.context.chatCards[task] == nil)
        }
        let followUp = NewMessage(text: "Explain the previous word independently", modelID: model.id,
            approveCloud: cloud, cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil)
        _ = try await f.service.message(in: f.chat.id, input: followUp, deviceID: f.owner)
        let later = try #require(try await store.claimQueuedReply())
        let current = await latest()
        let laterPin = try #require(current.context.requests[later.run.id])
        let base = try ChatContextPreparation.prepare(work: later.run, model: model, snapshot: current)
        var next = try await TurnSession(laterPin, latest: latest, work: later.run, model: model, registry: registry,
            base: base, componentStore: store, componentHost: f.service.host)
        #expect(try !next.plan(.reply, model: model).input.reviewableText().contains(marker))
        let reopened = try await AidesService(host: f.service.host)
        #expect(await reopened.store.snapshot().context.chatCards[task] == nil)
        completed.pruneChatCards(now: .distantFuture)
        #expect(completed.context.chatCards[task] == nil)
    }
}
#endif
