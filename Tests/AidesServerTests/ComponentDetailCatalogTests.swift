import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ComponentDetailCatalogTests {
    @Test func configurationIsScopedByKindEvenWhenOnlyOneSiblingHasAForm() throws {
        let bytes = Data("""
        {"schemaVersion":1,"id":"sample","name":"Sample","version":"1.0.0",
         "skills":[{"id":"agenda","entry":"a","name":"Agenda"}],
         "widgets":[{"id":"agenda","entry":"b","name":"Agenda"}],
         "views":[{"id":"today","entry":"c","name":"Agenda"}]}
        """.utf8)
        let manifest = try JSONDecoder().decode(ComponentManifest.self, from: bytes)
        let a = CJ.object(["type":.string("object"), "title":.string("Skill")])
        let b = CJ.object(["type":.string("object"), "title":.string("Widget")])
        for widget in [b, nil] {
            let package = InstalledComponent(manifest: manifest, source: "local", hashes: [:], installation: UUID(),
                definitions: ["a":.object(["configuration":a]), "b":.object(widget.map { ["configuration":$0] } ?? [:]),
                              "c":.object(["configuration":b])])
            var state = ServerState()
            state.installed = [package.storageKey:package]
            let catalog = try state.componentCatalog(.object([:]))
            let row = try #require(catalog["installations"]?.list.first)
            #expect(row["pages"]?["agenda"] == nil)
            #expect(row["pages"]?["today"]?["configuration"] == b)
            #expect(row["entryConfigurations"]?["skill.agenda"] == a)
            #expect(row["entryConfigurations"]?["widget.agenda"] == widget)
        }
    }
}

extension ComponentDetailCatalogTests {
    @Test func newSourceDefaultsRespectCallersAndPendingAreaDecisions() throws {
        let manifest = try JSONDecoder().decode(ComponentManifest.self, from: Data("""
        {"schemaVersion":1,"id":"sample","name":"Sample","version":"1.0.0",
         "connectors":[{"id":"main","entry":"a","name":"Primary"}]}
        """.utf8))
        let area = Area(name: "One", icon: .book, sortOrder: 0), installation = UUID(), workspace = UUID()
        func op(_ name: String, caller: String) -> CJ {
            .object(["id": .string(name), "availability": .array([.string(caller)]),
                     "execution": .object(["adapter": .string("mcp")]), "effects": .array([.string("read")])])
        }
        let definition = CJ.object(["operations": .array([op("inspect", caller: "view"),
            op("lookup", caller: "view"), op("unsupported", caller: "widget")])])
        let package = InstalledComponent(manifest: manifest, source: "local", hashes: [:], installation: installation,
                                         definitions: ["a":definition])
        var state = ServerState()
        state.workspaceID = workspace
        state.app.areas.append(area)
        state.installed = [package.storageKey:package]
        state.components.areaMembers = [area.id:[package.storageKey]]
        func projection(_ query: CJ) throws -> CJ? {
            let catalog = try state.componentCatalog(query)
            return catalog["installations"]?.list.first?["additionalSourceOperations"]?["main"]
        }
        let query = CJ.object(["area":.id(area.id)])
        #expect(try projection(.object([:])) == nil)
        #expect(try projection(query) == .array([.string("inspect"), .string("lookup")]))
        let signatures = try ActivationChoice.signatures(definition, package: package)
        state.components.activationChoices = [ActivationChoice(workspace: workspace, installation: installation,
            area: area.id, kind: .connector, entry: "main", binding: nil, version: "1.0.0", reviewed: signatures,
            selected: ["inspect", "unsupported"], enabled: true, removed: false)]
        #expect(try projection(query) == .array([.string("inspect")]))
        var source = ComponentBinding(area: area.id, component: package.storageKey, kind: .connector, entry: "main")
        state.bindings = [source]
        state.components.settings[source.id] = .object(["operations":.array([.string("inspect")])])
        try state.recordBindingChoice(source.id)
        #expect(try projection(query) == .array([.string("inspect"), .string("lookup")]))
        source.enabled = false
        state.bindings = [source]
        #expect(try projection(query) == .array([]))
        state.detach([source.id])
        #expect(try projection(query) == .array([]))
    }
}

#if DEBUG
extension ComponentDetailCatalogTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_PILOT_PACKS"] != nil))
    func calendarAdditionalSourceRequiresRedeemableAccessAndPreservesTheFirstSource() async throws {
        let w = try await LegacyCalendarFixture()
        defer { w.f.cleanup() }
        let old = try #require(w.connector)
        let before = await w.f.service.store.snapshot()
        let query = CJ.object(["area":.id(w.area), "hostCapabilities":HostCapability.advertisement])
        let item = try #require(try before.componentCatalog(query)["installations"]?.list.first)
        let operations = try #require(item["additionalSourceOperations"]?["calendar"])
        #expect(Set(operations.strings) == ["list","commit","agenda","schedule"])
        let source: [String:CJ] = ["area":.id(w.area), "installation":.id(w.installation),
            "kind":.string("connector"), "entry":.string("calendar"), "operations":operations,
            "requireReadySource":.bool(true), "timeZone":.string("UTC")]
        await #expect(throws: (any Error).self) {
            try await w.call("bind", ["binding":.object(source)])
        }
        let rejected = await w.f.service.store.snapshot()
        #expect(rejected.contextRevision == before.contextRevision)
        #expect(rejected.components.settings == before.components.settings)
        let dataset = try await w.call("createDataset", ["area":.id(w.area), "name":.string("Second"),
            "entry":.string("calendar"), "installation":.id(w.installation)]).identifier("dataset")
        let grant = CJ.object(["dataset":.id(dataset), "permissions":.array([.string("read"), .string("manage")])])
        var ready = source
        ready["slots"] = .object(["calendar":grant])
        try await w.call("bind", ["binding":.object(ready)])
        let committed = await w.f.service.store.snapshot()
        let rows = (committed.bindings ?? []).filter { $0.kind == .connector }
        #expect(rows.count == 2)
        #expect(committed.components.settings[old.id] == before.components.settings[old.id])
        let added = try #require(rows.first { $0.id != old.id })
        let settings = try #require(committed.components.settings[added.id])
        #expect(settings["operations"] == operations)
        #expect(settings["slots"]?["calendar"] == grant)
        #expect(settings["requireReadySource"] == nil)
        #expect(!added.eligible)
    }
}
#endif
