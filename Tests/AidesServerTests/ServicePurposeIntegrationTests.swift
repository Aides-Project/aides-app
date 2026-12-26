#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// Synthetic public service. The transport records the request only after
/// HostRequest.check(), the last check a provider performs before writing.
struct ServicePurposeIntegrationTests {
    private static let route = ServiceRoute(profile: "fixture.public", operation: "find", action: "read",
        origin: "", endpoint: .anonymous, methods: [], scopes: [], callers: ["view", "agent"],
        inputs: ["resource", "query"], uses: [.display, .cloudModel])

    private static var archive: LocalImport {
        let manifest = #"""
        {"id":"sample","name":"Sample","schemaVersion":1,"minAidesVersion":"0.8.3","version":"1.0.0",
        "connectors":[{"id":"library","name":"Library","entry":"connector/library.json"}],
        "views":[{"id":"panel","name":"Panel","entry":"views/panel.json","requires":["connector:library"]},
                 {"id":"temporary","name":"Temporary","entry":"views/temporary.json"}]}
        """#
        let connector = #"""
        {"resources":[{"id":"shelf","type":"resource"}],"operations":[
          {"id":"find","name":"Find","effects":["read","outbound"],"availability":["view","agent"],
           "resources":["shelf"],"input":{"type":"object","properties":{"query":{"type":"string"},"resource":{"type":"string"}}},
           "output":{"type":"object","properties":{"excerpt":{"type":"string"}},"required":["excerpt"]},
           "execution":{"adapter":"host","capability":"service","version":1,"action":"read","profile":{"id":"fixture.public"}}}
        ]}
        """#
        let view = #"""
        {"title":"Panel","actions":[{"id":"lookup","operation":"find"}],"layout":[{"type":"button","action":"lookup"}]}
        """#
        let temporary = #"""
        {"presentationVersion":4,"title":"@l10n:title","layout":[{"type":"text","text":"@l10n:title"}],
         "chat":[{"mode":"temporary","connector":"library","operation":"find","layout":"text","fields":["excerpt"]}]}
        """#
        return LocalImport(source: "test", files: ["component.json": Data(manifest.utf8),
            "views/temporary.json": Data(temporary.utf8), "locales/en.json": Data(#"{"title":"Reader"}"#.utf8),
            "connector/library.json": Data(connector.utf8), "views/panel.json": Data(view.utf8)])
    }

    @Test(arguments: ["allowed", "revokeBeforeService", "revokeBeforeModel", "view", "revokeBeforePickup"])
    func oneShotDelivery(_ scenario: String) async throws {
        try await DataPurposePolicy.$fixtureRoutes.withValue([Self.route]) {
            try await run(scenario)
        }
    }

    private func run(_ scenario: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.path])
        let service = try await AidesService(host: host)
        let registry = ComponentRegistry(workspace: host.directory)
        let store = service.store
        let area = Area(name: "Reading", icon: .book, sortOrder: 0)
        let chat = Chat(title: "Reader fixture", role: .area, areaID: area.id)
        let owner = PairedDevice(name: "First"), remote = PairedDevice(name: "Second")
        let connection = CloudConnection(method: .openAIKey, isEnabled: true)
        let model = ModelProfile(name: "Cloud", kind: .openAI, endpoint: "", model: "fixture",
                                 hasCredential: true, connectionID: connection.id)
        let (source, page) = try await store.update { state -> (ComponentBinding, ComponentBinding) in
            state.app.devices += [owner, remote]
            state.app.areas.append(area)
            state.app.chats = [chat]
            state.app.cloudConnections = [connection]
            state.app.models = [model]
            state.contextRevision = state.contextRevision ?? 0
            try registry.install(Self.archive, state: &state)
            let id = try #require(state.installed?.keys.first)
            state.components.areaMembers = [area.id: [id]]
            try state.saveBinding(.object(["installation": .string(id), "area": .id(area.id), "kind": .string("connector"),
                "entry": .string("library"), "eligible": .bool(true), "resources": .array([.string("selected")]),
                "dataPurposes": .array([.string("display"), .string("cloudModel")]),
                "operations": .array([.string("find")])]), registry: registry)
            let binding = try #require(state.bindings?.last)
            try state.saveBinding(.object(["installation": .string(id), "area": .id(area.id), "kind": .string("view"),
                "entry": .string("panel"), "connector": .id(binding.id)]), registry: registry)
            state.revise()
            return (binding, try #require(state.bindings?.last))
        }
        let attempted = Mutex(0)
        let sent = Mutex<[CJ]>([])
        let input: CJ = .object(["resource": .string("selected"), "query": .string("private-tool-query")])
        let result: CJ = .object(["excerpt": .string("bounded-reader-fragment")])
        @Sendable func revoke() async throws {
            try await store.update { state in
                var settings = try #require(state.components.settings[source.id]?.objectValue)
                settings["dataPurposes"] = .array([.string("display")])
                state.components.settings[source.id] = .object(settings)
                state.revise()
            }
        }
        let delivery = ComponentDelivery(testHostHandler: { request in
            attempted.withLock { $0 += 1 }
            if scenario == "revokeBeforeService" { try await revoke() }
            try await request.check()
            sent.withLock { $0.append(request.input) }
            return result
        })
        if scenario == "view" || scenario == "revokeBeforePickup" {
            let id = UUID()
            let payload: [String:CJ] = ["binding": .id(page.id), "area": .id(area.id), "version": .int(page.version),
                "hostCapabilities": HostCapability.advertisement, "requestID": .id(id), "operation": .string("find"),
                "readOnly": .bool(false), "input": input]
            var start = payload
            start["action"] = .string("invoke")
            let waiting = try await service.invokePage(.object(start), device: owner.id, delivery: delivery)
            #expect(waiting["status"] == .string("waiting"))
            var approve = payload
            approve["action"] = .string("approve")
            approve["approval"] = .id(id)
            approve["allow"] = .bool(true)
            let pending = await store.snapshot()
            #expect(pending.components.receipts[id]?["payload"] == nil)
            #expect(pending.components.receipts[id]?["summary"] == nil)
            approve["reviewDigest"] = try pending.reviewPage(id, payload: .object(approve), device: remote.id)["reviewDigest"]
            let receipt = try await service.invokePage(.object(approve), device: remote.id, delivery: delivery)
            #expect(receipt["data"] == nil)
            #expect(await store.snapshot().components.receipts[id]?["resultDigest"] == nil)
            if scenario == "revokeBeforePickup" {
                #expect(await store.snapshot().context.pageResults[id] != nil)
                try await store.update { state in
                    var fields = try #require(state.components.settings[source.id]?.objectValue)
                    fields["dataPurposes"] = .array([])
                    state.components.settings[source.id] = .object(fields)
                    state.revise()
                }
                #expect(await store.snapshot().context.pageResults[id] == nil)
                let lookup = CJ.object(approve)
                await #expect(throws: (any Error).self) {
                    try await service.pickupPageResult(id, payload: lookup, device: owner.id)
                }
                #expect(sent.withLock { $0 } == [input])
                return
            }
            let first = try await service.pickupPageResult(id, payload: .object(approve), device: owner.id)
            let second = try await service.pickupPageResult(id, payload: .object(approve), device: owner.id)
            #expect(first["data"] == result && second["data"] == nil)
            #expect(sent.withLock { $0 } == [input])
            return
        }

        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        let state = await latest()
        try host.saveAPIKey("fixture-key", for: state.keyFiles(for: connection).id(for: model))
        var selected = TurnSelection(revision: state.contextRevision ?? 0)
        selected.lookup = true
        selected.approved = [source.id]
        selected.modelID = model.id
        selected.connectionID = connection.id
        selected.credentialRevision = connection.credentialRevision
        let message = NewMessage(text: "Summarize my selected reading.", modelID: model.id, approveCloud: true,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: selected)
        _ = try await service.message(in: chat.id, input: message, deviceID: owner.id)
        let initial = try #require(try await store.claimQueuedReply())
        let task = initial.run.id
        let pin = try #require(await latest().context.requests[task])
        let operations = OperationGateway(registry: registry)
        await #expect(throws: ApprovalWait.self) {
            try await operations.invokeAgent(store: store, request: pin, binding: source, operation: "find",
                input: input, host: host, delivery: delivery, requestKey: "fixture")
        }
        #expect(sent.withLock { $0.isEmpty })
        let details = try await service.operationDetails(task, device: owner.id)
        let review = try #require(details.componentReview)
        let decision = OperationDecision(id: try review.identifier("operationID"), fingerprint: try review.field("digest"),
                                         sequence: try #require(details.sequence), approve: true)
        _ = try await service.decide(task, input: decision, device: owner.id)
        let claim = try #require(try await store.claimQueuedReply())
        let snapshot = await latest()
        let current = try #require(snapshot.context.requests[task])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: snapshot)
        var turn = try await TurnSession(current, latest: latest, work: claim.run, model: model, registry: registry,
            base: base, recovering: true, componentStore: store, componentHost: host, delivery: delivery)
        if scenario == "revokeBeforeService" {
            do { try await turn.continueActions(latest: latest); Issue.record("Expected revocation") } catch {}
            #expect(attempted.withLock { $0 } == 1)
            #expect(sent.withLock { $0.isEmpty })
            return
        }
        try await turn.continueActions(latest: latest)
        #expect(sent.withLock { $0 } == [input])
        #expect(!turn.needsLookup)
        // The service chose the same name as a legacy follow-up tool. A
        // model cannot reuse the excerpt as an outbound query.
        await #expect(throws: ComponentAdapterError.denied) {
            try await operations.invokeAgent(store: store, request: current, binding: source, operation: "find",
                input: .object(["resource": .string("selected"), "query": .string("bounded-reader-fragment")]),
                host: host, delivery: delivery, requestKey: "forward")
        }
        #expect(attempted.withLock { $0 } == 1)
        let plan = try turn.plan(.reply, model: model, privateTurn: true)
        let policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: registry)
        let bodies = Mutex<[String]>([])
        let client = ModelClient(exchange: { request in
            bodies.withLock { $0.append(String(decoding: request.httpBody ?? Data(), as: UTF8.self)) }
            let reply = #"{"status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"derived-fixture-answer"}]}]}"#
            return HTTPPayload(statusCode: 200, body: Data(reply.utf8))
        }, exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
        let gateway = ModelGateway(host: host, store: store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: client)
        if scenario == "revokeBeforeModel" {
            try await revoke()
            await #expect(throws: ApprovalExpired.self) { try await gateway.invoke(policy) }
            #expect(bodies.withLock { $0.isEmpty })
            return
        }
        let answer = try await gateway.invoke(policy)
        await #expect(throws: ApprovalExpired.self) { try await gateway.invoke(policy) }
        #expect(bodies.withLock { $0.count } == 1)
        let body = try #require(bodies.withLock { $0.first })
        #expect(body.contains("bounded-reader-fragment") && !body.contains("private-tool-query"))
        try await store.update { try $0.completeReply(claim, model: model, result: answer, trace: plan.trace) }
        let done = await latest()
        #expect(done.context.mail[task]?.reply == "derived-fixture-answer")
        let cards = try done.temporaryChatCardIDs(task: task, device: owner.id)
        if ChatProjection.available {
            let id = try #require(cards.first)
            let card = try done.chatCard(task: task, id: id, device: owner.id)
            #expect(card.rows.first?["excerpt"] == result["excerpt"])
            #expect(card.action == nil && card.expires != nil)
            #expect(throws: (any Error).self) { try done.chatCard(task: task, id: id, device: remote.id) }
        }
        let durable = try done.workspaceSnapshot()
        let rows = try done.workspaceRows()
        for bytes in [durable] + Array(rows.values) {
            let raw = String(decoding: bytes, as: UTF8.self)
            for marker in ["bounded-reader-fragment", "private-tool-query", "derived-fixture-answer"] {
                #expect(!raw.contains(marker))
            }
        }
        let completed = try #require(done.app.chats.first(where: { $0.id == chat.id })?.messages.first { $0.id == task })
        #expect(done.mailDisplay(completed, chatID: chat.id, deviceID: owner.id).text == "derived-fixture-answer")
        #expect(done.mailDisplay(completed, chatID: chat.id, deviceID: remote.id).text != "derived-fixture-answer")
        var replay = try AppJSON.decoder().decode(ServerState.self, from: durable)
        try replay.restoreRows(rows)
        #expect(replay.context.mail[task] == nil)
        #expect(replay.context.chatCards[task] == nil)
        #expect(replay.mailDisplay(completed, chatID: chat.id, deviceID: owner.id).text != "derived-fixture-answer")
        try await revoke()
        let revoked = await latest()
        #expect(revoked.context.mail[task] == nil)
        #expect(revoked.context.chatCards[task] == nil)
        #expect(revoked.mailDisplay(completed, chatID: chat.id, deviceID: owner.id).text != "derived-fixture-answer")
        #expect(bodies.withLock { $0.count } == 1)
        #expect(attempted.withLock { $0 } == 1)
    }
}
#endif
