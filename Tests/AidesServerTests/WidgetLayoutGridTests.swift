import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct WidgetLayoutGridTests {
    struct Fixture {
        let host: Host
        let service: AidesService
        let gateway: OperationGateway
        let first = Area(name: "A", icon: .book, sortOrder: 0)
        let other = Area(name: "B", icon: .book, sortOrder: 1)
        let local = PairedDevice(name: "Local")
        let peer = PairedDevice(name: "Peer")
        let state: ServerState
        let cards: [UUID]

        init(_ root: URL) async throws {
            host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path])
            service = try await AidesService(host: host)
            let registry = ComponentRegistry(workspace: host.directory)
            gateway = OperationGateway(registry: registry)
            let manifest = #"""
            {"id":"counts","name":"Counters","schemaVersion":1,"minAidesVersion":"0.5.0","version":"1.0.0",
             "connectors":[{"id":"source","name":"Source","entry":"connectors/source.json"}],
             "widgets":[{"id":"card","name":"Card","entry":"widgets/card.json","requires":["connector:source"]}]}
            """#
            let source = #"""
            {"operations":[{"id":"recent","name":"Recent counts","effects":["read"],"availability":["widget"],
              "input":{"type":"object"},"output":{"type":"object"},
              "execution":{"adapter":"storage","action":"list","collection":"rows"}}],
             "datasets":[{"id":"counts","name":"Counts","version":1,"collections":[{"id":"rows","schema":{"type":"object"}}]}]}
            """#
            let page = #"{"title":"Recent","layout":[{"type":"text","text":"Example"}]}"#
            var setup = await service.store.snapshot()
            setup.app.devices += [local, peer]
            setup.app.areas = [first, other]
            try registry.install(LocalImport(source: "test", files: ["component.json": Data(manifest.utf8),
                "connectors/source.json": Data(source.utf8), "widgets/card.json": Data(page.utf8)]), state: &setup)
            let key = try #require(setup.installed?.values.first?.storageKey)
            setup.components.areaMembers = [first.id: [key], other.id: [key]]
            var ids = [UUID]()
            for area in [first.id, other.id] {
                let connector = try setup.saveBinding(.object([
                    "installation": .string(key), "area": .id(area), "kind": .string("connector"),
                    "entry": .string("source"), "operations": .array([.string("recent")])
                ]), registry: registry, device: local.id)
                for i in 0..<3 {
                    var fields: [String:CJ] = ["installation": .string(key), "area": .id(area),
                        "kind": .string("widget"), "entry": .string("card"), "connector": .id(connector)]
                    if i == 1 { fields["order"] = .int(5); fields["size"] = .string("small") }
                    let id = try setup.saveBinding(.object(fields), registry: registry, device: local.id)
                    if area == first.id { ids.append(id) }
                }
            }
            cards = ids
            state = setup
            try await service.store.update { [setup] in $0 = setup }
        }
    }

    @Test func readOnlyLegacyProjectionAndInvalidAnchors() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await Fixture(root)
        var state = f.state
        let first = try #require(state.widgetGridCatalog(area: f.first.id))
        #expect(first["columns"] == nil)
        #expect(first["items"]?.list.count == 3)
        #expect(first["items"]?.list.first?["id"] == .id(f.cards[1]))
        #expect(first["items"]?.list.first?["size"] == .string("small"))
        #expect(first["items"]?.list.last?["size"] == .string("medium"))
        #expect(state.components.widgetLayout == nil)
        state.components.widgetColumns = [f.first.id: 4]
        let layout: [UUID:CJ] = [
            f.cards[0]: .object(["order": .int(2), "size": .string("large"), "name": .string("会议"),
                                 "layoutVersion": .int(2), "row": .int(3), "column": .int(2)]),
            f.cards[1]: .object(["layoutVersion": .int(2), "row": .int(.max), "column": .int(1)]),
            f.cards[2]: .object(["hidden": .bool(true), "layoutVersion": .int(99), "row": .int(0), "column": .int(0)])
        ]
        state.components.widgetLayout = layout
        let rows = try #require(state.widgetGridCatalog(area: f.first.id)?["items"]?.arrayValue)
        try #require(rows.count == 3)
        #expect(rows[0]["row"] == .int(3) && rows[0]["size"] == .string("large"))
        #expect(rows[0]["name"] == .string("会议") && rows[0]["hidden"] == .bool(false))
        #expect(rows[1]["row"] == nil && rows[1]["column"] == nil)
        #expect(rows[2]["row"] == nil && rows[2]["hidden"] == .bool(true))
        #expect(state.components.widgetLayout == layout)
        #expect(state.components.widgetRevision == f.state.components.widgetRevision)
        state.detach(Set(f.cards))
        #expect(state.components.widgetColumns?[f.first.id] == nil)
        #expect(state.components.widgetLayout?.isEmpty == true)
    }
}
