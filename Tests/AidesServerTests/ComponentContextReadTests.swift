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
        #expect(planner.contains("o1 Local fixture"))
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
