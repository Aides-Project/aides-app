import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct WidgetLayoutGridTests {
    struct Fixture {
        let host: AidesServer.Host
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
             "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}],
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
                "connector/source.json": Data(source.utf8), "widgets/card.json": Data(page.utf8)]), state: &setup)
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

extension WidgetLayoutGridTests {
    private func request(_ state: ServerState, area: UUID, hidden: Bool = false) throws -> CJ {
        let grid = try #require(state.widgetGridCatalog(area: area))
        let rows = try #require(grid["items"]?.arrayValue)
        try #require(rows.count == 3)
        let items = rows.enumerated().map { offset, row -> CJ in
            var new = row.objectValue ?? [:]
            new["order"] = nil
            new["placeholder"] = nil
            new["name"] = .string("小组件 \(offset)")
            new["size"] = .string(offset == 1 ? "large" : "small")
            new["hidden"] = .bool(hidden)
            if !hidden {
                new["row"] = .int(2)
                new["column"] = .int([3, 1, 0][offset])
            }
            return .object(new)
        }
        return .object([
            "action": .string("widgetLayout"), "area": .id(area), "workspaceID": .id(try #require(state.workspaceID)),
            "layoutVersion": .int(2), "revision": .int(state.contextRevision ?? 0),
            "widgetRevision": .int(state.components.widgetRevision ?? 0), "columns": .int(4),
            "requestID": .id(UUID()), "areaRevision": try #require(grid["areaRevision"]), "items": .array(items)
        ])
    }

    @Test func fullGridSaveDeduplicationAreaConflictsAndRecovery() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await Fixture(root)
        let a = try request(f.state, area: f.first.id)
        let b = try request(f.state, area: f.other.id, hidden: true)
        let stale = try request(f.state, area: f.first.id, hidden: true)
        let lookup = CJ.object([
            "action": .string("widgetLayoutReceipt"), "area": .id(f.first.id),
            "workspaceID": try #require(a["workspaceID"]), "requestID": try #require(a["requestID"])
        ])
        async let original = f.gateway.manage(a, device: f.local.id, service: f.service)
        async let duplicate = f.gateway.manage(a, device: f.local.id, service: f.service)
        let (result, again) = try await (original, duplicate)
        #expect(result == again)
        #expect(result["areaRevision"] == .int(1))
        let first = await f.service.store.snapshot()
        #expect(first.app.revision == f.state.app.revision + 1)
        #expect(first.contextRevision == f.state.contextRevision)
        #expect(first.components.settings == f.state.components.settings)
        #expect(try CJ.encoding(first.bindings) == CJ.encoding(f.state.bindings))
        #expect(first.components.widgetLayoutReceipts?.count == 1)
        #expect(first.components.widgetRevision == 1)
        let other = try await f.gateway.manage(b, device: f.peer.id, service: f.service)
        #expect(other["areaRevision"] == .int(2))
        let catalog = try await f.gateway.manage(.object(["action": .string("catalog"), "area": .id(f.first.id)]),
                                                 device: f.peer.id, service: f.service)
        #expect(catalog["widgetRevision"] == .int(2))
        let projected = try #require(catalog["widgetGrid"])
        #expect(projected["areaRevision"] == .int(1) && projected["columns"] == .int(4))
        #expect(projected["items"]?.list.compactMap { $0["column"]?.intValue } == [0, 1, 3])
        #expect(projected["items"]?.list.first?["name"] == .string("小组件 2"))
        let latest = await f.service.store.snapshot()
        let hidden = try #require(latest.widgetGridCatalog(area: f.other.id)?["items"]?.arrayValue)
        #expect(hidden.count == 3 && hidden.allSatisfy { $0["hidden"] == .bool(true) && $0["row"] == nil })
        for payload in [a, stale, lookup] {
            await #expect(throws: (any Error).self) {
                try await f.gateway.manage(payload, device: f.peer.id, service: f.service)
            }
        }
        var collision = a.objectValue ?? [:]
        collision["columns"] = .int(5)
        await #expect(throws: (any Error).self) {
            try await f.gateway.manage(.object(collision), device: f.local.id, service: f.service)
        }
        var old = try #require(a["items"]?.list.first?.objectValue)
        old["row"] = nil
        old["column"] = nil
        old["generation"] = nil
        let downgrade = CJ.object(["action": .string("widgetLayout"), "area": .id(f.first.id), "widgetRevision": .int(2),
                                   "revision": .int(latest.contextRevision ?? 0), "items": .array([.object(old)])])
        await #expect(throws: (any Error).self) {
            try await f.gateway.manage(downgrade, device: f.peer.id, service: f.service)
        }
        let reopened = try await AidesService(host: f.host)
        let recovered = try await f.gateway.manage(lookup, device: f.local.id, service: reopened)
        #expect(recovered == result)
        let restored = await reopened.store.snapshot()
        #expect(restored.components.widgetRevision == 2)
        #expect(restored.components.widgetLayout == latest.components.widgetLayout)
        #expect(restored.widgetGridCatalog(area: f.first.id) == projected)
        let updated = try request(restored, area: f.first.id, hidden: true)
        let receipt = try await f.gateway.manage(updated, device: f.peer.id, service: reopened)
        #expect(receipt["areaRevision"] == .int(3))
        try await reopened.store.update { current in
            current.app.devices.removeAll { $0.id == f.local.id }
        }
        await #expect(throws: (any Error).self) {
            try await f.gateway.manage(lookup, device: f.local.id, service: reopened)
        }
    }

    @Test func malformedOrUnauthorizedChangesAreAtomic() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await Fixture(root)
        let payload = try request(f.state, area: f.first.id)
        let rows = try #require(payload["items"]?.arrayValue)
        try #require(rows.count == 3)
        func replacing(_ key: String, _ value: CJ?) -> CJ {
            var fields = payload.objectValue ?? [:]
            fields[key] = value
            return .object(fields)
        }
        func change(_ key: String, _ value: CJ?) -> CJ {
            var list = rows
            var fields = rows[0].objectValue ?? [:]
            fields[key] = value
            list[0] = .object(fields)
            return replacing("items", .array(list))
        }
        var state = f.state
        for bad in [
            replacing("items", .array([rows[0], rows[2]])),
            replacing("items", .array([rows[0], rows[0], rows[1]])),
            replacing("items", .array(Array(repeating: rows[1], count: WidgetGrid.maxItems + 1))),
            replacing("columns", .int(1)), replacing("columns", .int(17)), replacing("columns", .number(3.5)),
            replacing("columns", .int(.max)), replacing("areaRevision", nil), replacing("widgetRevision", .int(2)),
            replacing("workspaceID", .id(UUID())), replacing("area", .id(f.other.id)), replacing("requestID", nil),
            replacing("layoutVersion", .int(3)), replacing("permission", .bool(true)),
            change("generation", .id(UUID())), change("version", .int(77)), change("id", .id(UUID())),
            change("enabled", .bool(true)), change("size", .string("wide")), change("width", .int(2)),
            change("name", .string("alias\n")), change("name", .string(String(repeating: "A", count: 81))),
            change("row", .number(1.5)), change("row", .int(.max)), change("row", .int(WidgetGrid.maxRows)),
            change("row", .int(-1)), change("column", .int(1)), change("column", .int(4)), change("column", nil)
        ] {
            #expect(throws: (any Error).self) { try state.saveWidgetLayout(bad, device: f.peer.id) }
        }
        #expect(throws: (any Error).self) { try state.saveWidgetLayout(payload, device: UUID()) }
        #expect(state.components.widgetRevision == f.state.components.widgetRevision)
        #expect(state.components.widgetLayout == nil && state.components.widgetLayoutReceipts == nil)
        #expect(state.app.revision == f.state.app.revision)
        var collided = state
        let original = try #require(state.bindings?.first { $0.id == f.cards[0] })
        var ambiguous = try #require(CJ.encoding(original).objectValue)
        ambiguous["area"] = .id(f.other.id)
        let duplicate = try JSONDecoder().decode(ComponentBinding.self, from: JSONEncoder().encode(CJ.object(ambiguous)))
        collided.bindings?.append(duplicate)
        #expect(collided.widgetGridCatalog(area: f.first.id) == nil)
        #expect(collided.widgetGridCatalog(area: f.other.id) == nil)
        #expect(throws: (any Error).self) { try collided.saveWidgetLayout(payload, device: f.local.id) }
        #expect(collided.components.widgetLayout == nil)
        let index = try #require(state.bindings?.firstIndex { $0.id == f.cards[0] })
        for reason in ["disabled", "project", "member", "expired", "connector", "generation"] {
            var copy = state
            switch reason {
            case "disabled": copy.bindings?[index].enabled = false
            case "project": copy.bindings?[index].projects = [UUID()]
            case "member": copy.components.areaMembers?[f.first.id] = []
            case "expired": copy.components.settings[f.cards[0]] = .object(["expires": .int(1)])
            case "connector": copy.bindings?[0].enabled = false
            default: copy.bindings?[index].generation = nil
            }
            #expect(throws: (any Error).self) { try copy.saveWidgetLayout(payload, device: f.local.id) }
            #expect(copy.components.widgetLayout == nil)
        }
    }
}
