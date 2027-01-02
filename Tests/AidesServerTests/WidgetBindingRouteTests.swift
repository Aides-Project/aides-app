import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct WidgetBindingRouteTests {
    /// Exercise the advanced binding API, not the bulk activation transaction.
    private func setup(_ f: OperationFixture) async throws -> [String:CJ] {
        let area = try #require(f.chat.areaID)
        let registry = ComponentRegistry(workspace: f.service.host.directory)
        let manifest = #"""
        {"id":"counts","name":"Counts","schemaVersion":1,"minAidesVersion":"0.5.0","version":"1.0.0",
         "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}],
         "widgets":[{"id":"card","name":"Card","entry":"widgets/card.json","requires":["connector:source"]}]}
        """#
        let source = #"""
        {"operations":[{"id":"recent","name":"Recent","effects":["read"],"availability":["widget"],
          "input":{"type":"object"},"output":{"type":"object"},
          "execution":{"adapter":"storage","action":"list","collection":"rows"}}],
         "datasets":[{"id":"counts","name":"Counts","version":1,"collections":[{"id":"rows","schema":{"type":"object"}}]}]}
        """#
        let card = #"""
        {"title":"Recent","dataSources":[{"id":"items","operation":"recent","input":{}}],
         "layout":[{"type":"text","text":"Example"}]}
        """#
        let package = LocalImport(source: "test", files: [
            "component.json": Data(manifest.utf8), "connector/source.json": Data(source.utf8),
            "widgets/card.json": Data(card.utf8)
        ])
        return try await f.service.store.update { state in
            state.contextRevision = 0
            try registry.install(package, state: &state)
            let key = CJ.string(try #require(state.installed?.keys.first))
            let result = try state.editDataset(.object([
                "action": .string("createDataset"), "installation": key, "area": .id(area),
                "entry": .string("source"), "name": .string("Synthetic")
            ]), in: registry)
            let connector = try state.saveBinding(.object([
                "installation": key, "area": .id(area), "kind": .string("connector"), "entry": .string("source"),
                "operations": .array([.string("recent")]), "dataset": try #require(result["dataset"])
            ]), registry: registry, device: f.owner)
            state.components.areaMembers = [area: [key.text]]
            return ["installation": key, "area": .id(area), "kind": .string("widget"),
                    "entry": .string("card"), "connector": .id(connector)]
        }
    }

    private func call(_ f: OperationFixture, _ device: UUID, _ action: String, _ fields: [String:CJ]) async throws -> CJ {
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: f.service.host.directory))
        var request = fields
        request["action"] = .string(action)
        request["revision"] = .int(await f.service.store.snapshot().contextRevision ?? 0)
        return try await gateway.manage(.object(request), device: device, service: f.service)
    }

    @Test(arguments: [true, false])
    func unplacedCardsDenyPageAndDataOnBothDevices(initiallyEnabled: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let area = try #require(f.chat.areaID)
        var fields = try await setup(f)
        var draft = fields
        draft["enabled"] = .bool(initiallyEnabled)
        if !initiallyEnabled { draft["connector"] = nil }
        _ = try await call(f, f.peer, "bind", ["binding": .object(draft)])
        let created = await f.service.store.snapshot()
        let first = try #require(created.bindings?.first { $0.kind == .widget })
        #expect(first.enabled == initiallyEnabled)
        #expect(created.components.widgetRevision == 1)
        #expect(created.components.widgetAreaRevisions?[area] == 1)
        #expect(created.components.widgetLayout?[first.id]?["hidden"] == .bool(true))
        if !initiallyEnabled {
            fields["id"] = .id(first.id)
            fields["version"] = .int(first.version)
            fields["enabled"] = .bool(true)
            _ = try await call(f, f.owner, "bind", ["binding": .object(fields)])
        }
        let ready = await f.service.store.snapshot()
        let widget = try ready.activeBinding(first.id)
        let page: [String:CJ] = ["area": .id(area), "binding": .id(widget.id), "version": .int(widget.version)]
        func read(_ device: UUID) async throws -> CJ {
            var payload = page
            payload["operation"] = .string("recent")
            payload["requestID"] = .id(UUID())
            payload["readOnly"] = .bool(true)
            payload["input"] = .object([:])
            return try await call(f, device, "invoke", payload)
        }
        for device in [f.owner, f.peer] {
            let catalog = try await call(f, device, "catalog", ["area": .id(area)])
            #expect(catalog["widgetRevision"] == .int(1))
            #expect(catalog["widgetGrid"]?["areaRevision"] == .int(1))
            let row = try #require(catalog["widgetGrid"]?["items"]?.list.first { $0["binding"] == .id(widget.id) })
            #expect(row["hidden"] == .bool(true))
            await #expect(throws: (any Error).self) { try await call(f, device, "page", page) }
            await #expect(throws: ComponentAdapterError.denied) { try await read(device) }
        }
        // Reject a legacy overwrite, then explicitly place the fixed-size instance.
        let item = CJ.object(["id": .id(widget.id), "version": .int(widget.version),
                              "size": .string("medium"), "name": .string("Recent"), "hidden": .bool(false)])
        await #expect(throws: (any Error).self) {
            try await call(f, f.owner, "widgetLayout", [
                "area": .id(area), "widgetRevision": .int(1), "items": .array([item])
            ])
        }
        try await placeFirstBoundWidget(widget, on: f.service, as: f.owner)
        for device in [f.owner, f.peer] {
            #expect(try await call(f, device, "page", page)["page"]?["title"] == .string("Recent"))
            #expect(try await read(device)["status"] == .string("ok"))
        }
        fields["id"] = .id(widget.id)
        fields["version"] = .int(widget.version)
        _ = try await call(f, f.peer, "bind", ["binding": .object(fields)])
        let placed = await f.service.store.snapshot()
        #expect(placed.components.widgetRevision == 2)
        #expect(placed.components.widgetLayout?[widget.id]?["hidden"] == .bool(false))
        #expect(placed.components.widgetLayout?[widget.id]?["name"] == .string(""))
    }

    @Test func editingALegacyWidgetWithoutLayoutDoesNotHideIt() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await WidgetLayoutGridTests.Fixture(root)
        let original = try f.state.activeBinding(f.cards[0])
        let connector = try f.state.pageConnector(original)
        let binding = CJ.object([
            "id": .id(original.id), "version": .int(original.version), "kind": .string("widget"),
            "area": .id(original.area), "installation": .string(original.component), "entry": .string(original.entry),
            "connector": .id(connector.id)
        ])
        let edit = CJ.object(["action": .string("bind"), "revision": .int(0), "binding": binding])
        try await f.service.store.update { $0.contextRevision = 0 }
        _ = try await f.gateway.manage(edit, device: f.peer.id, service: f.service)
        let after = await f.service.store.snapshot()
        #expect(after.components.widgetLayout == nil)
        #expect(after.components.widgetRevision == f.state.components.widgetRevision)
        let page = CJ.object(["action": .string("page"), "area": .id(original.area),
                              "binding": .id(original.id), "version": .int(original.version + 1)])
        let response = try await f.gateway.manage(page, device: f.local.id, service: f.service)
        #expect(response["page"]?["title"] == .string("Recent"))
    }

    @Test(arguments: [true, false])
    func anExistingWidgetCannotSwitchBetweenProjectAndArea(projectScoped: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        var fields = try await setup(f)
        let projectList = CJ.array([.id(f.project.id)])
        fields["projects"] = projectScoped ? projectList : .array([])
        _ = try await call(f, f.peer, "bind", ["binding": .object(fields)])
        let before = await f.service.store.snapshot()
        let widget = try #require(before.bindings?.first { $0.kind == .widget })
        fields["id"] = .id(widget.id)
        fields["version"] = .int(widget.version)
        for (key, value) in ["name": CJ.string("Edited"), "size": .string("large"), "order": .int(4)] {
            var changed = fields
            changed[key] = value
            await #expect(throws: (any Error).self) {
                try await call(f, f.owner, "bind", ["binding": .object(changed)])
            }
        }
        // Omitting projects also resolves to the whole Area on the wire.
        let replacements: [CJ?] = projectScoped ? [.array([]), nil] : [projectList]
        for replacement in replacements {
            var changed = fields
            changed["projects"] = replacement
            await #expect(throws: (any Error).self) {
                try await call(f, f.owner, "bind", ["binding": .object(changed)])
            }
        }
        let after = await f.service.store.snapshot()
        #expect(after.contextRevision == before.contextRevision)
        #expect(after.components.settings == before.components.settings)
        #expect(after.components.widgetLayout == before.components.widgetLayout)
        #expect(after.components.widgetRevision == before.components.widgetRevision)
        #expect(after.components.widgetAreaRevisions == before.components.widgetAreaRevisions)
        #expect(try CJ.encoding(after.bindings) == CJ.encoding(before.bindings))
        let page: [String:CJ] = ["binding": .id(widget.id), "area": .id(widget.area), "version": .int(widget.version)]
        for device in [f.owner, f.peer] {
            await #expect(throws: (any Error).self) { try await call(f, device, "page", page) }
            if projectScoped {
                var scoped = page
                scoped["project"] = .id(f.project.id)
                #expect(try await call(f, device, "page", scoped)["page"]?["title"] == .string("Recent"))
            }
        }
        // Same-scope edits remain available, including on the other device.
        _ = try await call(f, f.owner, "bind", ["binding": .object(fields)])
        let edited = await f.service.store.snapshot()
        #expect(try edited.activeBinding(widget.id).version == widget.version + 1)
        #expect(edited.components.widgetLayout == before.components.widgetLayout)
    }

    @Test func projectCardsSkipLayoutAndFailedAreaInitializationRollsBackBinding() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let fields = try await setup(f)
        var scoped = fields
        scoped["projects"] = .array([.id(f.project.id)])
        _ = try await call(f, f.peer, "bind", ["binding": .object(scoped)])
        let scopedState = await f.service.store.snapshot()
        #expect(scopedState.components.widgetRevision == nil)
        try await f.service.store.update { $0.components.widgetRevision = 9_007_199_254_740_991 }
        let before = await f.service.store.snapshot()
        #expect(before.components.widgetLayout == nil)
        #expect(before.components.widgetAreaRevisions == nil)
        await #expect(throws: (any Error).self) {
            try await call(f, f.owner, "bind", ["binding": .object(fields)])
        }
        let after = await f.service.store.snapshot()
        #expect(after.app.revision == before.app.revision)
        #expect(after.contextRevision == before.contextRevision)
        #expect(after.components.widgetRevision == before.components.widgetRevision)
        #expect(after.components.widgetLayout == nil)
        #expect(after.components.settings == before.components.settings)
        #expect(try CJ.encoding(after.bindings) == CJ.encoding(before.bindings))
    }
}
