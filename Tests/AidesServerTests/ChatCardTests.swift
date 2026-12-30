import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct ChatCardTests {
    private func json(_ text: String) throws -> CJ {
        try JSONDecoder().decode(CJ.self, from: Data(text.utf8))
    }

    @Test func boundedRowsAndIndependentArrayPaths() throws {
        let schema = try json(#"""
            {"type":"object","properties":{
              "groups":{"type":"array","items":{"type":"object","properties":{
                  "label":{"type":"string"},"amount":{"type":"string","format":"decimal"}}}},
              "other":{"type":"array","items":{"type":"object","properties":{"text":{"type":"string"}}}}
            }}
            """#)
        let input = try json(#"""
            {"groups":[{"label":"A","amount":"-0.10","secret":"redact"},{"label":"B"}],
             "other":[{"text":"separate"}],"extra":"hidden"}
            """#)
        let projection = try ChatCardProjection(input, fields: ["groups.label","groups.amount","other.text"], schema: schema)
        #expect(projection.rows == [["groups.label": .string("A"), "groups.amount": .string("-0.10")],
                                    ["groups.label": .string("B")], ["other.text": .string("separate")]])
        #expect(!projection.partial)
        let many = Array(repeating: CJ.object(["label":.string("row")]), count: 51)
        let limit = try ChatCardProjection(.object(["groups":.array(many)]), fields: ["groups.label"], schema: schema)
        #expect(limit.rows.count == 48)
        #expect(limit.partial)
        let empty = try ChatCardProjection(.object(["groups":.array([])]), fields: ["groups.label"], schema: schema)
        #expect(empty.rows.isEmpty)
        #expect(!empty.partial)
        #expect(throws: (any Error).self) { try ChatCardProjection(input, fields: ["groups.secret"], schema: schema) }
        #expect(throws: (any Error).self) { try ChatCardProjection(input, fields: ["groups"], schema: schema) }
    }

    @Test func mapsCannotBypassNativeReceiptsWithLegacyGenericDeclarations() throws {
        let maps = try json(#"{"adapter":"apple","profile":{"id":"apple.maps"}}"#)
        let ordinary = try json(#"{"adapter":"storage","action":"list"}"#)
        for layout in ["list", "table", "map"] {
            #expect(!ChatCardRecord.Authority.allowsGenericCard(execution: maps, layout: layout))
        }
        #expect(!ChatCardRecord.Authority.allowsGenericCard(execution: ordinary, layout: "map"))
        #expect(ChatCardRecord.Authority.allowsGenericCard(execution: ordinary, layout: "list"))
    }

    private var hostService: CJ {
        .object(["adapter":.string("host"), "capability":.string("service")])
    }

    @Test func componentStatusesRemainDataOutsideHostServiceEnvelopes() throws {
        let schema = try json(#"{"type":"object","properties":{"status":{"type":"string"}}}"#)
        let timer = try json(#"{"adapter":"javascript"}"#)
        let paused = try json(#"{"status":"paused","adapter":"host","capability":"service"}"#)
        let card = try ChatCardProjection(paused, fields: ["status"], schema: schema, execution: timer)
        #expect(card.serviceStatus == nil && !card.partial)
        #expect(card.rows == [["status":.string("paused")]])
        let account = try json(#"{"adapter":"host","capability":"account"}"#)
        let connection = try ChatCardProjection(paused, fields: ["status"], schema: schema, execution: account)
        #expect(connection.serviceStatus == "paused" && connection.partial)
        let command = try json(#"{"adapter":"host","capability":"command"}"#)
        let http = try json(#"{"adapter":"http","capability":"service"}"#)
        for route in [timer, command, http] {
            for code in ["failed", "expired", "restricted", "partial"] {
                let row = ["status":CJ.string(code)]
                let projection = try ChatCardProjection(.object(row), fields: ["status"], schema: schema, execution: route)
                #expect(projection.serviceStatus == nil && !projection.partial && projection.rows == [row])
            }
        }
    }

    @Test func serviceRefusalsNeverCountAsAnEmptySearch() throws {
        let schema = try json(#"""
            {"type":"object","properties":{"status":{"type":"string"},
             "items":{"type":"array","items":{"type":"object","properties":{"subject":{"type":"string"}}}}}}
            """#)
        for code in ["restricted","unavailable","rateLimited","unsupported","offline","signInRequired","expired","paused"] {
            // Mail searches have no status field in the declared row projection.
            let value = CJ.object(["items":.array([]), "status":.string(code), "reason":.string("private")])
            let card = try ChatCardProjection(value, fields: ["items.subject"], schema: schema, execution: hostService)
            #expect(card.serviceStatus == code)
            #expect(card.partial)
            #expect(card.rows.isEmpty)
        }
        let empty = try ChatCardProjection(.object(["status":.string("empty"), "items":.array([])]),
                                           fields: ["items.subject"], schema: schema, execution: hostService)
        #expect(!empty.partial && empty.serviceStatus == nil && empty.rows.isEmpty)
        let failed = try ChatCardProjection(.object(["status":.string("failed"), "items":.array([])]),
                                            fields: ["items.subject"], schema: schema, execution: hostService)
        #expect(failed.partial && failed.serviceStatus == "unavailable")
    }

    @Test func partialWithoutCursorAndDifferentNativePaginationConventions() throws {
        let schema = try json(#"""
            {"type":"object","properties":{"status":{"type":"string"},
             "items":{"type":"array","items":{"type":"object","properties":{
              "status":{"type":"string"},"title":{"type":"string"},"subject":{"type":"string"}}}}}}
            """#)
        let drive = try json(#"{"status":"partial","items":[{"title":"One","id":"hidden"}]}"#)
        let files = try ChatCardProjection(drive, fields: ["status","items.title"], schema: schema, execution: hostService)
        #expect(files.partial && files.serviceStatus == nil)
        #expect(files.rows.last == ["items.title":.string("One")])
        let mail = try json(#"{"status":"partial","items":[{"subject":"Two","version":"hidden"}]}"#)
        let search = try ChatCardProjection(mail, fields: ["items.subject"], schema: schema, execution: hostService)
        #expect(search.partial && search.serviceStatus == nil)
        #expect(search.rows == [["items.subject":.string("Two")]])
        let values: [(String,Bool)] = [
            (#"{"status":"partial","items":[]}"#, true),
            (#"{"status":"ok","items":[],"next":50}"#, true),
            (#"{"next":5,"hasMore":false}"#, false),
            (#"{"next":5,"hasMore":true}"#, true),
            (#"{"next":0}"#, false),
            (#"{"next":"opaque"}"#, true),
            (#"{"next":""}"#, false),
            (#"{"stale":true}"#, true),
            (#"{"more":true}"#, true),
            (#"{"items":[{"status":"restricted"}]}"#, false),
            (#"{"status":200}"#, false)
        ]
        for (raw, expected) in values {
            let card = try ChatCardProjection(json(raw), fields: ["items.status"], schema: schema, execution: hostService)
            #expect(card.partial == expected, "\(raw)")
            #expect(card.serviceStatus == nil)
        }
    }

    @Test func longDisplayTextRemainsBoundedAndFullyScreened() throws {
        let schema = try json(#"""
            {"type":"object","properties":{"text":{"type":"string"},
             "items":{"type":"array","items":{"type":"object","properties":{"title":{"type":"string"}}}}}}
            """#)
        let prefix = String(repeating: "a", count: 2040)
        let excerpt = prefix + "👩‍💻" + String(repeating: "b", count: 2045)
        #expect(excerpt.utf8.count == 4096)
        let rss = CJ.object(["text":.string(excerpt), "items":.array([.object(["title":.string("Source")])])])
        let card = try ChatCardProjection(rss, fields: ["text","items.title"], schema: schema)
        #expect(card.partial)
        #expect(card.rows == [["text":.string(prefix + "…")], ["items.title":.string("Source")]])
        let exact = String(repeating: "x", count: ChatCardProjection.maxScalarBytes)
        let full = try ChatCardProjection(.object(["text":.string(exact)]), fields: ["text"], schema: schema)
        #expect(!full.partial && full.rows == [["text":.string(exact)]])
        // Put the credential scheme at a word boundary, beyond the visible prefix.
        for suffix in ["Bearer sensitive", "password: fixture-value", "SSN 000-12-3456"] {
            let sensitive = CJ.object(["text":.string(exact + "\n" + suffix)])
            let hidden = try ChatCardProjection(sensitive, fields: ["text"], schema: schema)
            #expect(hidden.partial && hidden.rows.isEmpty)
        }
        let item = CJ.object(["title":.string(excerpt), "id":.string("one"), "version":.int(1)])
        let record = try ChatCardProjection(.object(["items":.array([item])]), fields: ["items.title"], schema: schema)
        #expect(record.partial && record.rows.isEmpty)
    }

    @Test func typedFieldsRemainProtectedWhenTheirNamesAreOrdinaryText() throws {
        let schema = try json(#"""
            {"type":"object","properties":{"text":{"type":"string"},
             "medicalHistory":{"type":"string"},"password":{"type":"string"}}}
            """#)
        let text = "medical history, password, 诊断：测试"
        let result = CJ.object(["text":.string(text), "medicalHistory":.string(text), "password":.string(text)])
        let visible = try ChatCardProjection(result, fields: ["text"], schema: schema)
        #expect(!visible.partial && visible.rows == [["text":.string(text)]])
        for key in ["medicalHistory", "password"] {
            #expect(throws: ComponentAdapterError.denied) {
                try ChatCardProjection(result, fields: [key], schema: schema)
            }
        }
    }

    @Test func unsafeLeavesAndMalformedLocatorsFailClosed() throws {
        let schema = try json(#"""
            {"type":"object","properties":{"token":{"type":"string"},"key":{"type":"string","format":"credential"},
             "text":{"type":"string"}}}
            """#)
        let input = try json(#"{"token":"secret","key":"hidden","text":"Bearer sensitive"}"#)
        for field in ["token","key","bad.key","text.text"] {
            #expect(throws: (any Error).self) { try ChatCardProjection(input, fields: [field], schema: schema) }
        }
        let blocked = try ChatCardProjection(input, fields: ["text"], schema: schema)
        #expect(blocked.partial && blocked.rows.isEmpty)
        let block = MessageBlock.componentChat(UUID())
        let forged = MessageBlock(id: block.id, kind: block.kind, fallback: "owned",
            payload: .object(["card":try #require(block.payload?["card"]), "rows":input]))
        #expect(forged.componentChatID == nil)
        #expect(MessageBlock(id: block.id, kind: "component", fallback: "fake",
                             payload: .object(["card":.id(UUID())])).componentChatID == nil)
    }

    #if DEBUG
    private func archive(temporary: Bool, list: Bool) throws -> LocalImport {
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/ComponentContract/chat-summary.json")
        let contracts = try JSONDecoder().decode([CJ].self, from: Data(contentsOf: path))
        let row = try #require(contracts.first { $0["name"] == .string("storage-list-inferred-row") })
        var files = try #require(row["files"]?.objectValue)
        var page = try #require(files["views/panel.json"]?.objectValue)
        var item = try #require(page["chat"]?.list.first?.objectValue)
        if temporary { item["mode"] = .string("temporary") }
        if !list {
            // A storage summary has no row identity. Exercise a live card
            // without bypassing the single-column restriction on list reads.
            var connector = try #require(files["connector/local.json"]?.objectValue)
            let summary = try json(#"""
            {"id":"summary","name":"First title","effects":["read"],"availability":["view","agent"],
             "input":{"type":"object"},"output":{"type":"object","properties":{"min":{"type":"string"}}},
             "execution":{"adapter":"storage","action":"summary","field":"title","slot":"local","collection":"rows"}}
            """#)
            connector["operations"] = .array([summary])
            files["connector/local.json"] = .object(connector)
            item["operation"] = .string("summary")
            item["fields"] = .array([.string("min")])
        }
        page["chat"] = .array([.object(item)])
        files["views/panel.json"] = .object(page)
        return LocalImport(source: "fixture", files: try files.mapValues { try JSONEncoder().encode($0) })
    }

    @Test(arguments: [true, false]) func gatewayAndReplyLifecycle(_ temporary: Bool) async throws {
        try await exerciseReply(temporary: temporary, list: false)
    }

    @Test(arguments: [true, false]) func columnReadDoesNotPromoteListCards(_ temporary: Bool) async throws {
        try await exerciseReply(temporary: temporary, list: true)
    }

    // A local list card saved by an older host holds private row identities.
    // Exercise the record verifier on a real gateway result in isolation.
    // This record never enters the live turn, model input or card store.
    private func checkPriorListCard(_ pin: ContextRequest, operation: ComponentContextRead, dataset: UUID,
                                    service: AidesService, registry: ComponentRegistry) async throws {
        let rows = try await OperationGateway(registry: registry).invokeAgent(store: service.store, request: pin,
            binding: operation.binding, operation: operation.id, input: .object([:]), host: service.host)
        let digest = LocalImport.digest(try JSONEncoder.sortedComponent(rows))
        let revision = try #require(operation.revision)
        let source = SourceLocation(operation.binding.id, version: operation.binding.version,
            position: "operation/list/\(revision)/\(digest)")
        let state = await service.store.snapshot()
        let record = try ChatCardRecord(state: state, request: pin, source: source,
            operation: operation.id, result: rows, partial: false)
        #expect(record.card.rows == [["items.title":.string("Synthetic title")]])
        #expect(record.records.compactMap { $0?.id } == ["opaque-row-id"])
        try record.verify(in: state, request: pin, device: pin.deviceID)
        for change in ["row", "version"] {
            var changed = state
            changed.components.datasets[dataset]?.records["rows"] = [.object([
                "id":.string("opaque-row-id"), "title":.string(change == "row" ? "new title" : "Synthetic title"),
                "version":.int(change == "version" ? 2 : 1)])]
            #expect(throws: ComponentAdapterError.conflict) {
                try record.verify(in: changed, request: pin, device: pin.deviceID)
            }
        }
    }

    private func exerciseReply(temporary: Bool, list: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let registry = ComponentRegistry(workspace: service.host.directory)
        let area = try #require(f.chat.areaID)
        let package = try archive(temporary: temporary, list: list)
        let name = list ? "list" : "summary"
        let (binding, dataset, page) = try await service.store.update { state -> (UUID, UUID, UUID) in
            try registry.install(package, state: &state)
            let installed = try #require(state.installed?.values.first)
            let key = CJ.string(installed.storageKey)
            state.components.areaMembers = [area: [installed.storageKey]]
            state.contextRevision = state.contextRevision ?? 0
            _ = try state.editDataset(.object(["action":.string("createDataset"),"installation":key,
                "area":.id(area),"entry":.string("local"),"name":.string("List A")]), in: registry)
            let id = try #require(state.components.datasets.keys.first)
            state.components.datasets[id]?.records["rows"] = [
                .object(["id":.string("opaque-row-id"),"title":.string("Synthetic title"),"version":.int(1)])
            ]
            try state.saveBinding(.object(["installation":key, "area":.id(area), "entry":.string("local"),
                "kind":.string("connector"), "operations":.array([.string(name)]), "dataset":.id(id)]),
                registry: registry, device: f.owner)
            let binding = try #require(state.bindings?.last?.id)
            try state.saveBinding(.object(["installation":key, "area":.id(area), "entry":.string("panel"),
                "kind":.string("view"), "connector":.id(binding)]), registry: registry, device: f.owner)
            return (binding, id, try #require(state.bindings?.last?.id))
        }
        let latest: @Sendable () async -> ServerState = { await service.store.snapshot() }
        var choice = TurnSelection(revision: await latest().contextRevision ?? 0)
        choice.lookup = true
        choice.modelID = f.model.id
        choice.approved = [binding]
        let input = NewMessage(text: list ? "Read the local list in Demo" : "Read the first title in Demo",
            modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, selection: choice)
        _ = try await service.message(in: f.chat.id, input: input, deviceID: f.owner)
        let claim = try #require(try await service.store.claimQueuedReply())
        let task = claim.run.id
        let initial = await latest()
        let pin = try #require(initial.context.requests[task])
        let context = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: initial)
        var turn = try await TurnSession(pin, latest: latest, work: claim.run, model: f.model, registry: registry,
            base: context, componentStore: service.store, componentHost: service.host)
        let prompt = try turn.plan(.lookup, model: f.model).input
        let operation = try #require(turn.catalog.operations.first { $0.binding.id == binding && $0.id == name })
        let offer = try #require(prompt.blocks.flatMap { $0.offers ?? [] }.first { $0.handle.hasPrefix(operation.handle + "-") })
        #expect(offer.op == "read_operation" && operation.explicit)
        let wrong = #"{"requests":[{"op":"invoke_operation","handle":"\#(offer.handle)","input":{}}]}"#
        await #expect(throws: LookupFailure.self) { try await turn.evaluate(wrong, latest: latest) }
        #expect(turn.reads == 0)
        let command = #"{"requests":[{"op":"read_operation","handle":"\#(offer.handle)","input":{}}]}"#
        let observation = try await turn.evaluate(command, latest: latest)
        #expect(observation.verified == 1)
        let plan = try turn.plan(.reply, model: f.model)
        let received = try plan.input.reviewableText()
        #expect(received.contains("Synthetic title") && !received.contains("opaque-row-id"))
        if list {
            let block = try #require(plan.input.blocks.first { $0.kind == .reference })
            let projected = try json(block.text)
            #expect(projected["items"] == .array([.object(["title":.string("Synthetic title")])]))
            #expect(await latest().context.pendingChatCards[task] == nil)
            try await checkPriorListCard(pin, operation: operation, dataset: dataset, service: service, registry: registry)
        }
        var withoutSource = await latest()
        #expect(withoutSource.prepareChatCards(task: task, trace: ContextTrace()).isEmpty)
        #expect(withoutSource.context.chatCards[task] == nil)
        let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: registry)
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
            localModels: service.localModels, client: ModelClient())
        let answer = try await gateway.invoke(policy)
        try await service.store.update { state in
            try state.completeReply(policy.claim, model: f.model, result: answer, trace: plan.trace)
        }
        let state = await latest()
        #expect(state.context.pendingChatCards[task] == nil)
        let original = try #require(state.app.chats.first?.messages.first { $0.id == task })
        let projected = state.projectChatCards(original, device: f.owner)
        if list {
            #expect(state.context.chatCards[task] == nil)
            #expect(projected.presentation?.blocks.contains { $0.kind == "component" } != true)
            #expect(try state.temporaryChatCardIDs(task: task, device: f.owner).isEmpty)
            return
        }
        let block = try #require(projected.presentation?.blocks.first { $0.kind == "component" })
        let id = try #require(block.componentChatID)
        let bytes = String(decoding: try AppJSON.encoder().encode(block), as: UTF8.self)
        #expect(!bytes.contains("Synthetic title") && !bytes.contains("opaque-row-id"))
        let card = try state.chatCard(task: task, id: id, device: f.owner)
        #expect(card.rows == [["min":.string("Synthetic title")]])
        #expect(card.page == (temporary ? nil : page))
        #expect((card.expires != nil) == temporary)
        #expect(throws: (any Error).self) { try state.chatCard(task: UUID(), id: id, device: f.owner) }
        #expect(throws: (any Error).self) { try state.chatCard(task: task, id: id, device: UUID()) }
        let rows = try state.workspaceRows()
        #expect((rows["cards:" + task.uuidString] == nil) == temporary)
        if temporary {
            #expect(original.presentation == nil)
            #expect(throws: (any Error).self) { try state.chatCardDestination(task: task, id: id, device: f.owner, index: 0) }
            #expect(try state.temporaryChatCardIDs(task: task, device: f.owner) == [id])
            #expect(try state.temporaryChatCardIDs(task: task, device: f.peer).isEmpty)
            #expect(throws: (any Error).self) { try state.chatCard(task: task, id: id, device: f.peer) }
            var expired = state
            expired.pruneChatCards(now: .distantFuture)
            #expect(expired.context.chatCards[task] == nil)
        } else {
            #expect(try state.chatCard(task: task, id: id, device: f.peer).rows == card.rows)
            let destination = try state.chatCardDestination(task: task, id: id, device: f.owner, index: 0)
            #expect(destination == .object(["view":.id(page)]))
            #expect(throws: (any Error).self) { try state.chatCardDestination(task: task, id: id, device: f.owner, index: 1) }
            let reopened = try await AidesService(host: service.host)
            let restored = await reopened.store.snapshot()
            #expect(try restored.chatCard(task: task, id: id, device: f.owner).rows == card.rows)
        }
        for change in ["workspace", "device", "page", "connector", "epoch", "memberEpoch", "dataset",
                       "package", "grant", "scope", "pause", "membership", "disable", "remove"] {
            var changed = state
            switch change {
            case "workspace": changed.workspaceID = UUID()
            case "device": changed.app.devices.removeAll { $0.id == f.owner }
            case "page": changed.bindings?.removeAll { $0.id == page }
            case "connector": changed.bindings?.removeAll { $0.id == binding }
            case "epoch": changed.components.areaEpochs = [area:UUID()]
            case "memberEpoch": changed.rotateComponentEpoch(card.installation.uuidString, in: area)
            case "membership": changed.components.areaMembers = [:]
            case "disable":
                let i = try #require(changed.bindings?.firstIndex { $0.id == binding })
                changed.bindings?[i].enabled = false
            case "dataset": changed.components.datasets[dataset]?.revision += 1
            case "pause": changed.components.pausedAreas = [area]
            case "remove": changed.installed?[card.installation.uuidString] = nil
            case "package": changed.installed?[card.installation.uuidString]?.generation = UUID()
            case "grant": changed.components.settings[binding] = .object(["operations":.array([])])
            default: changed.app.projects[0].areaID = UUID()
            }
            #expect(throws: (any Error).self) { try changed.chatCard(task: task, id: id, device: f.owner) }
            #expect(throws: (any Error).self) { try changed.chatCardDestination(task: task, id: id, device: f.owner, index: 0) }
            let hidden = changed.projectChatCards(original, device: f.owner)
            #expect(hidden.presentation?.blocks.contains(where: { $0.kind == "component" }) != true, "\(change)")
        }
    }
    #endif
}
