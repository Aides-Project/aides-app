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

    private func admit(_ f: OperationFixture, origin: UUID, cloud: Bool, target: UUID? = nil,
                       allowCloud: Bool = true) async throws
        -> (ComponentRegistry, ComponentBinding, ModelProfile, ChatModelRoute, ClaimedReply, ContextRequest) {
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
                    "device": .id(f.owner), "grant": .id(UUID()),
                    "resource": .string("synthetic-source"), "label": .string("Synthetic source"),
                    "revision": .int(binding.version), "cloud": .bool(cloud && allowCloud)])])
            try state.saveBinding(.object(["installation": .string(key), "area": .id(area), "entry": .string("panel"),
                "kind": .string("view"), "connector": .id(binding.id)]), registry: registry, device: f.owner)
            return binding
        }
        let state = await store.snapshot()
        let route = try #require(ChatModelRoute(model, in: state.app))
        var choice = TurnSelection(revision: state.contextRevision ?? 0)
        if cloud {
            try f.service.host.saveAPIKey("synthetic-model-token", for: state.keyFiles(for: connection).id(for: model))
            choice.connectionID = connection.id
            choice.credentialRevision = connection.credentialRevision
        }
        choice.lookup = true
        choice.modelID = model.id
        choice.approved = [binding.id]
        let input = NewMessage(text: "Use Demo to lookup apple", modelID: model.id, approveCloud: cloud,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, selection: choice, targetDevice: target,
            expectedRoute: route, requestID: UUID())
        _ = try await f.service.message(in: f.chat.id, input: input, deviceID: origin)
        let claim = try #require(try await store.claimQueuedReply())
        let request = try #require(await store.snapshot().context.requests[claim.run.id])
        return (registry, binding, model, route, claim, request)
    }

    /// Exercise the production broker. Only the dictionary service at the
    /// far end is synthetic. Even an identical session nonce on another
    /// paired device must not allow it to claim or complete this ticket.
    private struct Bridge: Sendable {
        let store: StateStore<ServerState>
        let workspace: UUID
        let session = UUID()

        @discardableResult
        func receive(_ action: AppleBridgeCall.Action, from device: UUID, ticket: AppleBridgeReply? = nil,
                     value: CJ? = nil) async throws -> AppleBridgeReply {
            let caps = AppleCapabilities(os: "fixture", version: "0.8.1", session: .interactive, services: [
                AppleServiceStatus(profile: DictionaryChat.profile, access: .authorized, operations: ["lookup"])
            ])
            let call = AppleBridgeCall(action, workspace: workspace, session: session,
                capabilities: action == .register ? caps : nil, ticket: ticket?.ticket, lease: ticket?.lease,
                result: value.map { AppleResult(value: $0) })
            return try await AppleBroker.shared.receive(call, from: device, in: store)
        }

        func claim(target: UUID, peer: UUID) async throws -> AppleBridgeReply {
            for _ in 0..<200 {
                let ticket = try await receive(.poll, from: target)
                if ticket.ticket != nil {
                    #expect(try await receive(.poll, from: peer).ticket == nil)
                    await #expect(throws: (any Error).self) { try await receive(.claim, from: peer, ticket: ticket) }
                    let lease = try await receive(.claim, from: target, ticket: ticket)
                    try await receive(.check, from: target, ticket: lease)
                    return lease
                }
                try await Task.sleep(for: .milliseconds(15))
            }
            throw AppleFailure.timeout
        }
    }

    @Test(arguments: [false, true], [false, true])
    func definitionNeverEntersAgentEvidence(_ remote: Bool, _ cloud: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let origin = remote ? f.peer : f.owner
        let other = remote ? f.owner : f.peer
        let (registry, binding, model, route, claim, pin) = try await admit(f, origin: origin, cloud: cloud,
            target: cloud ? f.owner : nil)
        let area = binding.area
        let store = f.service.store
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        let task = claim.run.id
        let initial = await latest()
        let context = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: initial)
        let marker = "SYNTHETIC-DICTIONARY-ONLY"
        let term = marker + "-MATCH"
        let definition = marker + "-DEFINITION" + String(repeating: "中", count: 2500)
        let bridge = Bridge(store: store, workspace: pin.scope.workspaceID)
        try await bridge.receive(.register, from: f.owner)
        try await bridge.receive(.register, from: f.peer)
        var turn = try await TurnSession(pin, latest: latest, work: claim.run, model: model, registry: registry,
            base: context, componentStore: store, componentHost: f.service.host)
        let prompt = try turn.plan(.lookup, model: model).input
        let op = try #require(turn.catalog.operations.first { $0.binding.id == binding.id && $0.id == "lookup" })
        let offers = prompt.blocks.flatMap { $0.offers ?? [] }.filter { $0.handle.hasPrefix(op.handle + "-") }
        try #require(offers.count == 1)
        let offer = try #require(offers.first)
        try #require(offer.op == "read_operation")
        let wrong = #"{"requests":[{"op":"invoke_operation","handle":"\#(offer.handle)","input":{"text":"apple"}}]}"#
        await #expect(throws: LookupFailure.self) { try await turn.evaluate(wrong, latest: latest) }
        #expect(turn.reads == 0)
        #expect(try await bridge.receive(.poll, from: f.owner).ticket == nil)
        let receiver = Task {
            let lease = try await bridge.claim(target: f.owner, peer: f.peer)
            let call = try #require(lease.invocation)
            #expect(call.target == f.owner && call.origin == origin && call.caller == "agent")
            #expect(call.profile == DictionaryChat.profile && call.operation == "lookup" && !call.mutation)
            #expect(call.resource == "synthetic-source" && call.input == .object(["text": .string("apple")]))
            let value = CJ.object(["source": .string("system"), "term": .string(term), "found": .bool(true),
                                   "definition": .string(definition), "truncated": .bool(false)])
            await #expect(throws: (any Error).self) {
                try await bridge.receive(.complete, from: f.peer, ticket: lease, value: value)
            }
            try await bridge.receive(.complete, from: f.owner, ticket: lease, value: value)
            await #expect(throws: (any Error).self) {
                try await bridge.receive(.complete, from: f.owner, ticket: lease, value: value)
            }
        }
        defer { receiver.cancel() }
        let command = #"{"requests":[{"op":"\#(offer.op)","handle":"\#(offer.handle)","input":{"text":"apple"}}]}"#
        let observation = try await turn.evaluate(command, latest: latest)
        try await receiver.value
        try await bridge.receive(.disconnect, from: f.owner)
        try await bridge.receive(.disconnect, from: f.peer)
        let pending = await latest()
        #expect(pending.context.pendingChatCards[task]?.count == 1)
        #expect(pending.agentReceipts(task).isEmpty)
        #expect(pending.context.appleReviews.isEmpty)
        #expect(try turn.evidence().checked(for: pin).operations.isEmpty)
        #expect(!String(decoding: try pending.workspaceSnapshot(), as: UTF8.self).contains(marker))
        #expect(try pending.workspaceRows().values.allSatisfy { !String(decoding: $0, as: UTF8.self).contains(marker) })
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
            "device":.id(origin), "requestDigest":.string(try older.actionStamp(pin)), "binding":.id(binding.id),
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
        let id = try #require(completed.temporaryChatCardIDs(task: task, device: origin).first)
        let card = try completed.chatCard(task: task, id: id, device: origin)
        #expect(card.rows.first?["term"] == .string(term))
        #expect(card.rows.first?["definition"] == .string(definition))
        #expect(card.expires != nil && card.page == nil && card.action == nil && !card.partial)
        #expect(try completed.temporaryChatCardIDs(task: task, device: other).isEmpty)
        #expect(throws: (any Error).self) { try completed.chatCard(task: task, id: id, device: other) }
        let reply = try #require(completed.app.chats.first { $0.id == f.chat.id }?.messages.first { $0.id == task })
        #expect(completed.projectChatCards(reply, device: origin).presentation?.blocks.contains { $0.componentChatID == id } == true)
        #expect(completed.projectChatCards(reply, device: other).presentation?.blocks.contains { $0.componentChatID == id } != true)
        #expect(!String(decoding: try completed.workspaceSnapshot(), as: UTF8.self).contains(marker))
        #expect(try completed.workspaceRows().values.allSatisfy { !String(decoding: $0, as: UTF8.self).contains(marker) })
        for change in ["revoke", "rebind", "origin", "target", "unbind", "pause", "membership", "disable", "uninstall"] {
            var stale = completed
            switch change {
            case "revoke": stale.components.settings[binding.id] = nil
            case "rebind":
                var settings = try #require(stale.components.settings[binding.id]?.objectValue)
                var source = try #require(settings["apple"]?.objectValue)
                source["device"] = .id(f.peer)
                source["grant"] = .id(UUID())
                settings["apple"] = .object(source)
                stale.components.settings[binding.id] = .object(settings)
            case "origin": stale.app.devices.removeAll { $0.id == origin }
            case "target": stale.app.devices.removeAll { $0.id == f.owner }
            case "unbind": stale.bindings?.removeAll { $0.id == binding.id }
            case "pause": stale.components.pausedAreas = [area]
            case "membership": stale.components.areaMembers = [:]
            case "disable":
                let i = try #require(stale.bindings?.firstIndex { $0.id == binding.id })
                stale.bindings?[i].enabled = false
            default: stale.installed?[binding.component] = nil
            }
            #expect(throws: (any Error).self) { try stale.chatCard(task: task, id: id, device: origin) }
            stale.pruneChatCards()
            #expect(stale.context.chatCards[task] == nil)
        }
        let followUp = NewMessage(text: "Explain the previous word independently", modelID: model.id,
            approveCloud: cloud, cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, expectedRoute: route, requestID: UUID())
        _ = try await f.service.message(in: f.chat.id, input: followUp, deviceID: other)
        let later = try #require(try await store.claimQueuedReply())
        let current = await latest()
        let laterPin = try #require(current.context.requests[later.run.id])
        #expect(throws: (any Error).self) { try current.chatCard(task: later.run.id, id: id, device: other) }
        let base = try ChatContextPreparation.prepare(work: later.run, model: model, snapshot: current)
        var next = try await TurnSession(laterPin, latest: latest, work: later.run, model: model, registry: registry,
            base: base, componentStore: store, componentHost: f.service.host)
        #expect(try !next.plan(.reply, model: model).input.reviewableText().contains(marker))
        let reopened = try await AidesService(host: f.service.host)
        #expect(await reopened.store.snapshot().context.chatCards[task] == nil)
        completed.pruneChatCards(now: .distantFuture)
        #expect(completed.context.chatCards[task] == nil)
    }

    @Test(arguments: ["wrongTarget", "noCloud", "offline", "revoked"])
    func failedRemoteLookupCannotStageOrForwardResults(_ reason: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (registry, binding, _, _, _, pin) = try await admit(f, origin: f.peer, cloud: reason == "noCloud",
            target: reason == "wrongTarget" ? f.peer : f.owner, allowCloud: false)
        let store = f.service.store
        let bridge = Bridge(store: store, workspace: pin.scope.workspaceID)
        if reason != "offline" { try await bridge.receive(.register, from: f.owner) }
        try await bridge.receive(.register, from: f.peer)
        let read = Task {
            try await OperationGateway(registry: registry).invokeAgent(store: store, request: pin,
                binding: binding, operation: "lookup", input: .object(["text": .string("apple")]), requestKey: "lookup")
        }
        defer { read.cancel() }
        if reason == "revoked" {
            let lease = try await bridge.claim(target: f.owner, peer: f.peer)
            try await store.update { $0.components.settings[binding.id] = nil }
            let late = CJ.object(["source": .string("system"), "term": .string("apple"), "found": .bool(true),
                                  "definition": .string("SYNTHETIC-LATE"), "truncated": .bool(false)])
            await #expect(throws: (any Error).self) {
                try await bridge.receive(.complete, from: f.owner, ticket: lease, value: late)
            }
        }
        await #expect(throws: (any Error).self) { try await read.value }
        if reason != "offline" {
            #expect(try await bridge.receive(.poll, from: f.owner).ticket == nil)
            try await bridge.receive(.disconnect, from: f.owner)
        }
        #expect(try await bridge.receive(.poll, from: f.peer).ticket == nil)
        try await bridge.receive(.disconnect, from: f.peer)
        let state = await store.snapshot()
        #expect(state.context.pendingChatCards[pin.taskID] == nil)
        #expect(state.context.chatCards[pin.taskID] == nil)
        #expect(state.agentReceipts(pin.taskID).isEmpty)
    }
}
#endif
