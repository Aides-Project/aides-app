import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct DatasetMigrationTests {
    private enum Fault: Error { case interrupted }
    private struct Fixture {
        let registry: ComponentRegistry
        let set: ComponentDataset
        let target: CJ
        let package: InstalledComponent
        let state: ServerState
        let request: [String:CJ]

        init() throws {
            let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
            registry = ComponentRegistry(workspace:root)
            let area = Area(name:"Lab",icon:.book,sortOrder:0)
            var current = ServerState()
            current.app.areas.append(area)
            let manifest = #"{"schemaVersion":1,"minAidesVersion":"0.5.0","name":"Example","version":"1.0.0","id":"test","connectors":[{"id":"ledger","name":"Ledger","entry":"connector/ledger.json"}]}"#
            let original = #"""
            {"id":"book","name":"Book","version":1,"collections":[
              {"id":"categories","schema":{"type":"object","properties":{"id":{"type":"string"}}}},
              {"id":"rows","unique":["label"],"references":{"category":"categories"},
               "schema":{"type":"object","properties":{"id":{"type":"string"},"label":{"type":"string"},"category":{"type":"string"}},"required":["id","label"]}}
            ]}
            """#
            let next = #"""
            {"id":"book","name":"Book","version":2,
             "migration":{"from":1,"changes":[{"collection":"rows","rename":{"label":"title","category":"tag"},"add":["amount"]}]},
             "collections":[
              {"id":"categories","schema":{"type":"object","properties":{"id":{"type":"string"}}}},
              {"id":"rows","unique":["title"],"references":{"tag":"categories"},
               "schema":{"type":"object","properties":{"id":{"type":"string"},"title":{"type":"string"},"tag":{"type":"string"},
                   "amount":{"type":"string","format":"decimal","scale":2,"default":"1.20"}},"required":["id","title","amount"]}}
            ]}
            """#
            target = try JSONDecoder().decode(CJ.self,from:Data(next.utf8))
            let source = try JSONDecoder().decode(CJ.self,from:Data(original.utf8))
            var data = ComponentDataset(area:area.id,name:"Only local",definition:source,manager:UUID())
            data.revision = 3
            data.records = ["categories":[.object(["id":.string("a")])],
                "rows":[.object(["id":.string("one"),"label":.string("private text"),"category":.string("a"),"version":.int(7)])]]
            set = data
            current.components.datasets[data.id] = data
            let input = LocalImport(source:"fixture",files:["component.json":Data(manifest.utf8),
                "connector/ledger.json":Data("{\"datasets\":[\(next)]}".utf8)])
            try registry.install(input,state:&current)
            package = try #require(current.installed?.values.first)
            state = current
            request = ["dataset":.id(data.id),"area":.id(area.id),"installation":.string(package.storageKey)]
        }

        func preview(_ state:inout ServerState) throws -> CJ {
            var payload = request
            payload["action"] = .string("migrationPreview")
            return try #require(state.editDataset(.object(payload),in:registry)["migration"])
        }

        func transfer(_ ticket:CJ?) -> CJ {
            var payload = request
            payload["migration"] = ticket
            payload["action"] = .string("transfer")
            return .object(payload)
        }
        func cleanup() { try? FileManager.default.removeItem(at:registry.workspace) }
    }

    @Test func explicitUpgradeWithFaultsAndReopen() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let key = f.set.id, registry = f.registry
        var original = f.state
        #expect(original.components.datasets[key]?.definition == f.set.definition)
        let ticket = try f.preview(&original)
        #expect(!String(decoding:try JSONEncoder().encode(ticket),as:UTF8.self).contains("private text"))
        #expect(original.components.datasets[key]?.revision == 3)
        #expect(throws:(any Error).self) { try original.editDataset(f.transfer(nil),in:registry) }
        let store = try StateStore(directory:registry.workspace,defaultState:original)
        for fault in [DatasetMigration.Phase.copied,.converted,.validated] {
            do {
                try await store.update { state in
                    let source = try #require(state.components.datasets[key])
                    let draft = try DatasetMigration(source:source,target:f.target,package:f.package) { phase in
                        if phase == fault { throw Fault.interrupted }
                    }
                    state.components.datasets[key] = draft.candidate
                }
                Issue.record("Fault was ignored")
            } catch Fault.interrupted { }
            let saved = try #require(try StateStore<ServerState>.readExisting(directory:registry.workspace))
            #expect(saved.components.datasets[key]?.records == f.set.records)
            #expect(saved.components.datasets[key]?.revision == 3)
        }

        let request = f.transfer(ticket)
        do {
            try await store.checkedUpdate(check:{ _,_ in throw Fault.interrupted }) { state in
                _ = try state.editDataset(request,in:registry)
            }
            Issue.record("Expected a transaction failure")
        } catch Fault.interrupted { }
        #expect(try StateStore<ServerState>.readExisting(directory:registry.workspace)?.components.datasets[key]?.revision == 3)
        try await store.update { state in _ = try state.editDataset(request,in:registry) }
        let reopened = try StateStore(directory:registry.workspace,defaultState:ServerState())
        let saved = try #require(await reopened.snapshot().components.datasets[key])
        #expect(saved.definition == f.target)
        #expect(saved.revision == 4 && saved.manager == f.package.installation)
        #expect(saved.records["rows"] == [.object(["id":.string("one"),"title":.string("private text"),"tag":.string("a"),
                                                  "amount":.string("1.20"),"version":.int(7)])])
        #expect(throws:(any Error).self) {
            var current = original
            _ = try current.editDataset(request,in:registry)
            _ = try current.editDataset(request,in:registry)
        }
    }

    @Test func refuseStaleDigestWrongAreaAndInvalidRelationships() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        var state = f.state
        let ticket = try f.preview(&state)
        for field in ["sourceDigest","resultDigest","packageDigest","from","to","revision"] {
            var modified = try #require(ticket.objectValue)
            modified[field] = .string("mismatch")
            #expect(throws:(any Error).self) { try state.editDataset(f.transfer(.object(modified)),in:f.registry) }
        }
        var request = try #require(f.transfer(ticket).objectValue)
        request["area"] = .id(UUID())
        #expect(throws:(any Error).self) { try state.editDataset(.object(request),in:f.registry) }
        state.components.datasets[f.set.id]?.name = "Changed"
        #expect(throws:(any Error).self) { try state.editDataset(f.transfer(ticket),in:f.registry) }
        var broken = f.set
        broken.records["categories"] = []
        #expect(throws:(any Error).self) { try DatasetMigration(source:broken,target:f.target,package:f.package) }
        broken = f.set
        broken.records["rows"]?.append(.object(["id":.string("two"),"label":.string("private text"),"category":.string("a")]))
        #expect(throws:(any Error).self) { try DatasetMigration(source:broken,target:f.target,package:f.package) }
        #expect(state.components.datasets[f.set.id]?.revision == 3)
    }
}
