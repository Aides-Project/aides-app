import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct ChatCardDocumentTests {
    @Test func longDocumentExcerptsAreScreenedBeforeClipping() throws {
        let schema = try JSONDecoder().decode(CJ.self, from: Data(#"""
            {"type":"object","properties":{"items":{"type":"array","items":{"type":"object",
            "properties":{"text":{"type":"string"}}}}}}
            """#.utf8))
        let id = UUID()
        let prefix = String(repeating: "文", count: 681)
        let text = prefix + "👩‍💻" + String(repeating: "本", count: 518)
        func project(_ value: String, document: Bool = true) throws -> ChatCardProjection {
            let row = CJ.object(["id": .id(id), "version": .int(4), "text": .string(value)])
            return try ChatCardProjection(.object(["items": .array([row])]), fields: ["items.text"],
                                          schema: schema, documentSearch: document)
        }
        let projected = try project(text)
        #expect(text.count == 1200)
        #expect(projected.partial)
        #expect(projected.rows == [["items.text": .string(prefix + "…")]])
        #expect(try project(text + "Bearer sensitive").rows.isEmpty)
        for value in ["说明Bearer abc-123", "Bearer abc-123\n" + text,
                      text + "\nBearer abc-123", text + "密码：x", text + " SSN 000-12-3456"] {
            let protected = try project(value)
            #expect(protected.partial && protected.rows.isEmpty)
        }
        for suffix in ["诊断：测试", "说明Bearer", " StandardBearer guide"] {
            let ordinary = try project(text + suffix)
            #expect(ordinary.partial && ordinary.rows == projected.rows)
        }
        #expect(try project(text, document: false).rows.isEmpty)
    }

    #if DEBUG
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_CHAT_LIBRARY_ZIP"] != nil))
    func installedSearchPinsCopiesAndKeepsReferencesExplicit() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_CHAT_LIBRARY_ZIP"])
        try await checkInstalledSearch(path: path, expectsCard: true)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_LEGACY_LIBRARY_ZIP"] != nil))
    func library130SearchCannotCreateAnUndeclaredChatCard() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_LEGACY_LIBRARY_ZIP"])
        try await checkInstalledSearch(path: path, expectsCard: false)
    }

    private func checkInstalledSearch(path: String, expectsCard: Bool) async throws {
        let package = try ComponentArchive.unpack(Data(contentsOf: URL(fileURLWithPath: path)))
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let registry = ComponentRegistry(workspace: service.host.directory)
        let gateway = OperationGateway(registry: registry)
        let area = try #require(f.chat.areaID)
        let dataset = ComponentDataset(area: area, name: "Approved", definition: ComponentDataset.documents)
        let other = ComponentDataset(area: area, name: "Unrelated", definition: ComponentDataset.documents)
        let permissions = ["list", "search", "reference"]
        @Sendable func slots(_ allowed: [String]) -> CJ {
            .object(["documents": .object(["dataset": .id(dataset.id), "permissions": .array(allowed.map(CJ.string))])])
        }
        let (binding, page) = try await service.store.update { state -> (UUID, UUID) in
            try registry.install(package, state: &state)
            let key = try #require(state.installed?.keys.first)
            state.components.areaMembers = [area: [key]]
            state.contextRevision = state.contextRevision ?? 0
            state.components.datasets[dataset.id] = dataset
            state.components.datasets[other.id] = other
            try state.saveBinding(.object(["installation": .string(key), "area": .id(area), "entry": .string("documents"),
                "kind": .string("connector"), "operations": .array([.string("list"), .string("search")]),
                "slots": slots(permissions)]), registry: registry, device: f.owner)
            let binding = try #require(state.bindings?.last?.id)
            try state.saveBinding(.object(["installation": .string(key), "area": .id(area), "entry": .string("library"),
                "kind": .string("view"), "connector": .id(binding)]), registry: registry, device: f.owner)
            return (binding, try #require(state.bindings?.last?.id))
        }
        let latest: @Sendable () async -> ServerState = { await service.store.snapshot() }
        func upload(_ target: UUID, _ text: String) async throws {
            let before = await latest()
            let bytes = Data(text.utf8)
            let copy = CJ.object(["name": .string("Report.md"), "digest": .string(LocalImport.digest(bytes)),
                                   "content": .string(bytes.base64EncodedString())])
            let input = CJ.object(["action": .string("importDocuments"), "workspaceID": .id(try #require(before.workspaceID)),
                "area": .id(area), "dataset": .id(target), "revision": .int(try #require(before.contextRevision)),
                "version": .int(try #require(before.components.datasets[target]?.revision)), "files": .array([copy])])
            _ = try await gateway.manage(input, device: f.peer, service: service)
        }
        try await upload(other.id, "prism forbidden")
        // Two overlapping passages in one copy. The last is over 2048 bytes.
        let first = "prism " + String(repeating: "光", count: 534)
        let last = "prism " + String(repeating: "谱", count: 700)
        try await upload(dataset.id, first + last)
        let before = await latest()
        let connector = try before.activeBinding(binding)
        let view = try before.activeBinding(page)
        let installed = try #require(before.installed?[view.component])
        let definition = try #require(installed.definition(view))
        let summaries = try ChatSummaryDeclaration.parse(definition)
        if expectsCard {
            try #require(summaries.contains {
                $0.mode == "summary" && $0.connector == connector.entry && $0.operation == "search"
            }, "AIDES_CHAT_LIBRARY_ZIP must declare a Library chat summary for document search.")
        } else {
            try #require(installed.manifest.version == "1.3.0" && summaries.isEmpty)
        }
        let response = try await service.invokePage(.object([
            "action": .string("invoke"), "area": .id(area), "binding": .id(page), "source": .string("find"),
            "version": .int(view.version), "requestID": .id(UUID()), "operation": .string("search"),
            "presentationVersion": .int(4), "hostCapabilities": HostCapability.advertisement,
            "readOnly": .bool(false), "input": .object(["query": .string("prism")])
        ]), device: f.peer)
        let viewResult = try #require(response["data"])
        let hits = try #require(viewResult["items"]?.arrayValue)
        #expect(viewResult["revision"] == nil && viewResult["partial"] == .bool(false))
        #expect(hits.count == 2 && hits.contains { $0["text"] == .string(last) })
        let doc = try #require(before.documents?.first { $0.binding == dataset.id })
        #expect(hits.allSatisfy { $0["id"] == .id(doc.id) && $0["version"] == .int(doc.version) })
        #expect(throws: ComponentAdapterError.self) {
            try before.grantedDocuments(connector, slot: "documents", permission: "read")
        }
        var choice = TurnSelection(revision: before.contextRevision ?? 0)
        choice.lookup = true
        choice.modelID = f.model.id
        choice.approved = [binding]
        let input = NewMessage(text: "Find passages about prism in Library", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, selection: choice)
        _ = try await service.message(in: f.chat.id, input: input, deviceID: f.owner)
        let claim = try #require(try await service.store.claimQueuedReply())
        let task = claim.run.id
        let initial = await latest()
        let request = try #require(initial.context.requests[task])
        let context = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: initial)
        var turn = try await TurnSession(request, latest: latest, work: claim.run, model: f.model, registry: registry,
            base: context, componentStore: service.store, componentHost: service.host)
        let prompt = try turn.plan(.lookup, model: f.model).input
        let op = try #require(turn.catalog.operations.first { $0.binding.id == binding && $0.id == "search" })
        let execution = try #require(op.descriptor["execution"])
        let copies = try #require(try ChatCardDocuments(execution: execution, binding: connector, state: initial))
        let hidden = try #require(before.documents?.first { $0.binding == other.id })
        for invalid in [hidden, LibraryDocument(id: doc.id, binding: dataset.id, name: doc.name,
                                               digest: doc.digest, version: doc.version + 1)] {
            let hit = CJ.object(["id": .id(invalid.id), "version": .int(invalid.version), "name": .string(invalid.name)])
            #expect(throws: ComponentAdapterError.self) { try copies.validate(.object(["items": .array([hit])])) }
        }
        let offers = prompt.blocks.flatMap { $0.offers ?? [] }.filter { $0.handle.hasPrefix(op.handle + "-") }
        try #require(offers.count == 1)
        let offer = try #require(offers.first)
        try #require(offer.op == "read_operation" && offer.name.hasPrefix(op.title + " ["))
        let wrong = #"{"requests":[{"op":"invoke_operation","handle":"\#(offer.handle)","input":{"query":"prism"}}]}"#
        await #expect(throws: LookupFailure.invalidResponse) { try await turn.evaluate(wrong, latest: latest) }
        #expect(turn.reads == 0 && turn.verifiedIDs.isEmpty)
        let untouched = await latest()
        #expect(untouched.agentReceipts(task).isEmpty && untouched.context.pendingChatCards[task] == nil)
        let command = #"{"requests":[{"op":"\#(offer.op)","handle":"\#(offer.handle)","input":{"query":"prism"}}]}"#
        let observation = try await turn.evaluate(command, latest: latest)
        try #require(observation.verified == 1 && turn.reads == 1)
        let checked = await latest()
        let pendingCards = checked.context.pendingChatCards[task] ?? []
        try #require(pendingCards.count == (expectsCard ? 1 : 0))
        let plan = try turn.plan(.reply, model: f.model)
        let source = try #require(plan.trace.sources.first {
            $0.location.id == binding && $0.location.position.hasPrefix("operation/search/")
        })
        let delivered = try plan.input.reviewableText()
        #expect(delivered.contains("prism 光") && delivered.contains("prism 谱"))
        #expect(!delivered.contains("prism forbidden") && !delivered.contains(hidden.id.uuidString))
        let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: registry)
        let model = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
            localModels: service.localModels, client: ModelClient())
        let answer = try await model.invoke(policy)
        try await service.store.update { state in
            try state.completeReply(policy.claim, model: f.model, result: answer, trace: plan.trace)
        }
        let state = await latest()
        #expect(state.context.pendingChatCards[task] == nil)
        let selection = try #require(state.context.requests[task]?.selection)
        #expect(selection.documents.isEmpty && selection.reference == nil && selection.record == nil)
        let key = try #require(state.context.traces[task]?.sources.first { $0.location == source.location }?.id)
        _ = try state.citation(task, key: key)
        let original = try #require(state.app.chats.first { $0.id == f.chat.id }?.messages.first { $0.id == task })
        for device in [f.owner, f.peer] {
            let projected = state.projectChatCards(original, device: device)
            let ids = projected.presentation?.blocks.compactMap(\.componentChatID) ?? []
            #expect(ids == pendingCards.map { $0.card.id })
            #expect(try state.temporaryChatCardIDs(task: task, device: device).isEmpty)
        }
        if !expectsCard {
            #expect(state.context.chatCards[task] == nil)
            try await upload(dataset.id, "prism replacement")
            let replaced = await latest()
            #expect(throws: (any Error).self) { try replaced.citation(task, key: key) }
            return
        }
        let pending = try #require(pendingCards.first)
        #expect(pending.source == source.location)
        let record = try #require(state.context.chatCards[task]?.first)
        #expect(record.card.id == pending.card.id)
        let id = record.card.id
        let card = try state.chatCard(task: task, id: id, device: f.peer)
        #expect(record.revision == 1 && record.records.allSatisfy { $0 == nil })
        #expect(card.rows.count == 2 && card.partial && card.page == page && card.action == nil)
        #expect(Set(card.rows.compactMap { $0["items.location"]?.stringValue }).count == 2)
        #expect(card.rows.allSatisfy { $0["items.name"] == .string("Report.md") && $0["items.text"] != nil })
        #expect(card.rows.contains { $0["items.text"]?.stringValue?.hasSuffix("…") == true })
        #expect(!card.rows.contains { $0["items.text"]?.stringValue?.contains("forbidden") == true })
        #expect(try state.chatCardDestination(task: task, id: id, device: f.peer, index: 1) == .object(["view": .id(page)]))
        #expect(record.source == source.location)
        for permission in ["search", "reference"] {
            var revoked = state
            var settings = try #require(revoked.components.settings[binding]?.objectValue)
            settings["slots"] = slots(permissions.filter { $0 != permission })
            revoked.components.settings[binding] = .object(settings)
            #expect(throws: (any Error).self) { try revoked.chatCard(task: task, id: id, device: f.peer) }
            #expect(throws: (any Error).self) { try revoked.citation(task, key: key) }
        }
        var stale = state
        stale.documents = [LibraryDocument(id: doc.id, binding: dataset.id, name: doc.name,
                                           digest: doc.digest, version: doc.version + 1)]
        #expect(throws: (any Error).self) { try stale.chatCard(task: task, id: id, device: f.owner) }
        try await upload(dataset.id, "prism replacement")
        let replaced = await latest()
        #expect(throws: (any Error).self) { try replaced.chatCard(task: task, id: id, device: f.owner) }
        #expect(throws: (any Error).self) { try replaced.chatCardDestination(task: task, id: id, device: f.peer, index: 0) }
        #expect(throws: (any Error).self) { try replaced.citation(task, key: key) }
    }
    #endif
}
