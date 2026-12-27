import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct ComponentContextReadTests {
    @Test func scopedAgentReadsThroughLiveStoreAndRestoresOnlyVerifiedEvidence() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let library = root.appending(path:"fixture")
        try FileManager.default.createDirectory(at:root, withIntermediateDirectories:true)
        try FileManager.default.copyItem(at:ComponentTests.library, to:library)
        let connector = #"""
        {"datasets":[{"id":"counts","name":"Counts","version":1,"collections":[{"id":"rows","schema":{"type":"object"}}]}],
         "operations":[
           {"id":"list","name":"Check counts","input":{"type":"object"},"output":{"type":"object"},
            "execution":{"adapter":"storage","action":"list","collection":"rows"},
            "effects":["read"],"availability":["agent","view"]},
           {"id":"remove","name":"Not permitted","input":{"type":"object"},"output":{"type":"object"},
            "execution":{"adapter":"storage","action":"delete","collection":"rows"},
            "effects":["delete"],"availability":["agent"]},
           {"id":"remote","name":"Not exported","input":{"type":"object"},"output":{"type":"object"},
            "execution":{"adapter":"http","method":"GET","url":"https://example.org/counts"},
            "effects":["read","outbound"],"availability":["agent"]}
         ]}
        """#
        try Data(connector.utf8).write(to:library.appending(path:"connector/documents.json"))
        let fixture = try LookupFixture(root, question:"Check counts", library:library)
        var state = fixture.state
        state.documents = []
        let binding = try #require(state.bindings?.first(where: { $0.kind == .connector }))
        let package = try #require(state.installed?[binding.component])
        let schema = try #require(package.definition(binding)?["datasets"]?.list.first)
        var data = ComponentDataset(area:binding.area,name:"Test counts",definition:schema,manager:package.installation)
        data.records["rows"] = [.object(["id":.string("synthetic-private-record")])]
        state.components.datasets[data.id] = data
        state.components.settings[binding.id] = .object(["dataset":.id(data.id),"name":.string("Local fixture"),
            "operations":.array([.string("list"),.string("remote"),.string("remove")])])
        let registry = fixture.registry
        let model = fixture.model
        let (_, old) = try OperationGateway(registry:registry).runCatalog(for:fixture.pin,in:state,local:true,checking:nil)
        #expect(old.operations.isEmpty)
        var request = fixture.pin
        request.basis = nil
        request.basisVersion = nil
        try request.freeze(work:fixture.work, model:model, in:state)
        state.context.requests[request.taskID] = request
        let store = try StateStore(directory:root,defaultState:state)
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        let base = try ChatContextPreparation.prepare(work:fixture.work, model:model, snapshot:state)
        var turn = try await TurnSession(request,latest:latest,work:fixture.work,model:model,registry:registry,base:base,componentStore:store)
        let planner = try turn.plan(.lookup,model:model).input.reviewableText()
        #expect(planner.contains(#""handle":"o1","name":"Local fixture"#))
        #expect(planner.contains(#""op":"read_operation""#))
        #expect(!planner.contains("o1 Local fixture"))
        #expect(!planner.contains("Not permitted") && !planner.contains("Not exported") && !planner.contains("synthetic-private-record"))
        let invalid = #"{"requests":[{"op":"read_operation","handle":"o1","input":{},"url":"https://bad.example/"}]}"#
        #expect(throws:(any Error).self) { try Lookup.parse(invalid) }
        let query = #"{"requests":[{"op":"read_operation","handle":"o1","input":{}}]}"#
        let facts = try await turn.evaluate(query, latest:latest)
        #expect(facts.gained && facts.verified == 1 && turn.reads == 1)
        let plan = try turn.plan(.reply,model:model)
        #expect(try plan.input.reviewableText().contains("synthetic-private-record"))
        #expect(plan.trace.restricted)
        let evidence = try turn.evidence()
        #expect(!String(decoding: try AppJSON.encoder().encode(evidence),as:UTF8.self).contains("synthetic-private-record"))
        var resumed = try await TurnSession(request,latest:latest,work:fixture.work,model:model,registry:registry,base:base,
                                             recovering:true,componentStore:store)
        try await resumed.restore(evidence, latest:latest)
        #expect(resumed.reads == 1)
        #expect(try resumed.plan(.reply,model:model).input.reviewableText().contains("synthetic-private-record"))

        var changed = state
        changed.components.settings[UUID()] = .object(["name":.string("unrelated")])
        try plan.dependencies.validate(request,state:changed,registry:registry)
        changed.components.datasets[data.id]?.revision += 1
        #expect(throws:StorageError.self) { try plan.dependencies.validate(request,state:changed,registry:registry) }
        changed = state
        changed.components.settings[binding.id] = nil
        #expect(throws:StorageError.self) { try plan.dependencies.validate(request,state:changed,registry:registry) }
    }
}

extension ComponentContextReadTests {
    @Test func oneQueryRequiresIndependentViewWidgetAndRunAuthority() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path])
        let service = try await AidesService(host: host)
        let initial = await service.store.snapshot()
        let fixture = try LookupFixture(host.directory, question: "Check the latest counts", initialState: initial)
        let registry = fixture.registry
        let gateway = OperationGateway(registry: registry)
        let manifest = #"""
        {"id":"counts","name":"Counters","schemaVersion":1,"minAidesVersion":"0.5.0","version":"1.0.0",
         "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}],
         "views":[{"id":"detail","name":"Detail","entry":"views/detail.json","requires":["connector:source"]}],
         "widgets":[{"id":"card","name":"Card","entry":"widgets/card.json","requires":["connector:source"]}]}
        """#
        let connector = #"""
        {"datasets":[{"id":"counts","name":"Counts","version":1,"collections":[{"id":"rows","schema":{"type":"object"}}]}],
         "operations":[{"id":"recent","name":"Recent counts","effects":["read"],"availability":["view","widget","agent"],
          "input":{"type":"object","properties":{"limit":{"type":"integer"}},"required":["limit"]},"output":{"type":"object"},
          "execution":{"adapter":"storage","action":"list","collection":"rows"}}]}
        """#
        let page = #"""
        {"title":"Recent","dataSources":[{"id":"counts","operation":"recent","input":{"limit":1}}],
         "layout":[{"type":"stat","title":"Count","source":"counts","fields":["total"]}]}
        """#
        let archive = LocalImport(source: "test", files: ["component.json": Data(manifest.utf8),
            "connector/source.json": Data(connector.utf8), "views/detail.json": Data(page.utf8),
            "widgets/card.json": Data(page.utf8)])
        var state = fixture.state
        state.documents = []
        let area = try #require(fixture.pin.scope.areaID)
        try registry.install(archive, state: &state)
        let package = try #require(state.installed?.values.first { $0.manifest.id == "counts" })
        let installation = CJ.string(package.storageKey)
        _ = try state.editDataset(.object(["action": .string("createDataset"), "installation": installation,
            "area": .id(area), "entry": .string("source"), "name": .string("Readings")]), in: registry)
        let dataset = try #require(state.components.datasets.keys.first)
        let first = CJ.object(["id": .string("private-count-alpha"), "value": .int(128)])
        state.components.datasets[dataset]?.records["rows"] = [first, .object(["id": .string("private-count-beta")])]
        try state.saveBinding(.object(["installation": installation, "area": .id(area), "kind": .string("connector"),
            "entry": .string("source"), "operations": .array([.string("recent")]), "dataset": .id(dataset)]), registry: registry)
        let binding = try #require(state.bindings?.last)
        // Freeze before granting either page. A run cannot borrow a page's authority.
        var request = fixture.pin
        request.basis = nil
        request.basisVersion = nil
        try request.freeze(work: fixture.work, model: fixture.model, in: state)
        state.context.requests[request.taskID] = request
        func attach(_ kind: String, _ entry: String) throws -> ComponentBinding {
            try state.saveBinding(.object(["installation": installation, "area": .id(area), "kind": .string(kind),
                "entry": .string(entry), "connector": .id(binding.id)]), registry: registry)
            return try #require(state.bindings?.last)
        }
        let view = try attach("view", "detail")
        let widget = try attach("widget", "card")
        #expect(try state.pageConnector(view).id == binding.id)
        #expect(try state.pageConnector(widget).id == binding.id)
        let query = try #require(package.definition(view)?["dataSources"]?.list.first)
        #expect(package.definition(widget)?["dataSources"]?.list.first == query)
        let op = try query.field("operation")
        let input = try #require(query["input"])
        let snapshot = state
        let store = service.store
        try #require(snapshot.workspaceID == initial.workspaceID && snapshot.schemaVersion == initial.schemaVersion)
        try await store.update { $0 = snapshot }
        func read(_ page: ComponentBinding) async throws -> CJ {
            let reply = try await service.invokePage(.object(["action": .string("invoke"), "area": .id(area),
                "binding": .id(page.id), "version": .int(page.version), "requestID": .id(UUID()),
                "operation": .string(op), "readOnly": .bool(true), "input": input]), device: request.deviceID)
            return try #require(reply["data"])
        }
        func agent() async throws -> CJ {
            try await gateway.invokeAgent(store: store, request: request, binding: binding, operation: op, input: input)
        }
        let expected = CJ.object(["total": .int(2), "items": .array([first]), "revision": .int(0)])
        let detail = try await read(view)
        let card = try await read(widget)
        #expect(detail == expected && card == detail)

        // Both pages already read the data. Neither the saved chat nor either model
        // input can see the result until the agent issues the matching read.
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        let afterPages = await latest()
        let base = try ChatContextPreparation.prepare(work: fixture.work, model: fixture.model, snapshot: afterPages)
        var turn = try await TurnSession(request, latest: latest, work: fixture.work, model: fixture.model,
                                         registry: registry, base: base, componentStore: store)
        let messages = String(decoding: try AppJSON.encoder().encode(afterPages.app.chats), as: UTF8.self)
        let direct = try turn.plan(.reply, model: fixture.model).input.reviewableText()
        let directory = try turn.plan(.lookup, model: fixture.model).input.reviewableText()
        #expect(directory.contains(#""handle":"o1","name":"Counters"#))
        #expect(![messages, direct, directory].contains { $0.contains("private-count-") })
        let lookup = #"{"requests":[{"op":"read_operation","handle":"o1","input":{"limit":1}}]}"#
        let result = try await turn.evaluate(lookup, latest: latest)
        #expect(result.verified == 1)
        // A verified sample is evidence, not proof the task is complete.
        // The model can stop, or ask for another genuinely needed input.
        var next = turn
        let follow = try next.plan(.lookup, model: fixture.model).input
        #expect(follow.applicationInstructions.contains(#"{"action":"answer"}"#))
        #expect(follow.applicationInstructions.contains(#""requests""#))
        #expect(follow.blocks.contains { $0.text.contains("returned 1, limit 1") })
        #expect(!follow.blocks.contains { $0.text.contains("private-count-beta") })
        let stopped = try await next.evaluate(#"{"action":"answer"}"#, latest: latest)
        #expect(stopped.answer && next.reads == turn.reads)
        let plan = try turn.plan(.reply, model: fixture.model)
        #expect(!plan.input.blocks.contains { $0.text.contains("private-count-beta") })
        let location = SourceLocation(binding.id, version: binding.version, position: op)
        #expect(plan.dependencies.uses.contains(.operation(location, 0)))
        let evidence = try #require(plan.input.blocks.first { $0.text.contains("private-count-alpha") })
        let projected = try JSONDecoder().decode(CJ.self, from: Data(evidence.text.utf8))
        #expect(projected == card && projected == detail)

        // Each revoked principal loses only its own access. Keep the same
        // operation, input, connector grant, and dataset for all three checks.
        try await store.update { $0.detach([view.id]) }
        await #expect(throws: (any Error).self) { try await read(view) }
        #expect(try await read(widget) == expected)
        #expect(try await agent() == expected)
        try await store.update { $0.detach([widget.id]) }
        await #expect(throws: (any Error).self) { try await read(widget) }
        #expect(try await agent() == expected)
        try await store.update { current in
            current.components.settings = snapshot.components.settings
            current.context.requests[fixture.work.id]?.attemptID = UUID()
        }
        await #expect(throws: StorageError.self) { try await agent() }
        #expect(try await read(view) == expected)
        #expect(try await read(widget) == expected)
    }
}
