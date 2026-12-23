import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct WidgetLayoutTests {
    @Test func layoutHasIndependentConcurrencyAndNeverRebinds() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path])
        let service = try await AidesService(host: host)
        let registry = ComponentRegistry(workspace: host.directory)
        let gateway = OperationGateway(registry: registry)
        let main = PairedDevice(name: "Desk"), peer = PairedDevice(name: "Peer")
        let first = Area(name: "A", icon: .folder, sortOrder: 0)
        let other = Area(name: "B", icon: .folder, sortOrder: 1)
        var initial = await service.store.snapshot()
        initial.app.devices += [main, peer]
        initial.app.areas = [first, other]
        let manifest = #"""
        {"id":"counts","name":"Counters","schemaVersion":1,"minAidesVersion":"0.5.0","version":"1.0.0",
         "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}],
         "widgets":[{"id":"card","name":"Card","entry":"widgets/card.json","requires":["connector:source"]}]}
        """#
        let connector = #"""
        {"operations":[{"id":"recent","name":"Recent counts","effects":["read"],"availability":["widget"],
          "input":{"type":"object"},"output":{"type":"object"},
          "execution":{"adapter":"storage","action":"list","collection":"rows"}}],
         "datasets":[{"id":"counts","name":"Counts","version":1,"collections":[{"id":"rows","schema":{"type":"object"}}]}]}
        """#
        let page = #"{"title":"Recent","layout":[{"type":"text","text":"Example"}]}"#
        try registry.install(LocalImport(source: "test", files: ["component.json": Data(manifest.utf8),
            "connector/source.json": Data(connector.utf8), "widgets/card.json": Data(page.utf8)]), state: &initial)
        let package = try #require(initial.installed?.values.first)
        let installation = CJ.string(package.storageKey)
        try initial.saveBinding(.object(["installation": installation, "area": .id(first.id), "kind": .string("connector"),
            "entry": .string("source"), "operations": .array([.string("recent")])]), registry: registry)
        let source = try #require(initial.bindings?.last)
        for _ in 0..<2 {
            try initial.saveBinding(.object(["installation": installation, "area": .id(first.id), "kind": .string("widget"),
                "name": .string("Panel"), "entry": .string("card"), "connector": .id(source.id)]), registry: registry)
        }
        let before = initial
        try await service.store.update { $0 = before }
        let widgets = try #require(before.bindings?.filter { $0.kind == .widget })
        func row(_ widget: ComponentBinding, hidden: Bool) -> CJ {
            .object(["id": .id(widget.id), "version": .int(widget.version), "size": .string("large"),
                     "name": .string("Personal"), "hidden": .bool(hidden)])
        }
        let visible = row(widgets[1], hidden: false), hidden = row(widgets[0], hidden: true)
        func request(_ rows: [CJ], area: UUID, revision: Int = 0) -> CJ {
            .object(["action": .string("widgetLayout"), "area": .id(area), "items": .array(rows),
                     "revision": .int(before.contextRevision ?? 0), "widgetRevision": .int(revision)])
        }
        var history = before
        let approval = UUID()
        let widget = widgets[0]
        history.components.receipts[approval] = .object([
            "status": .string("ok"), "operation": .string("recent"), "area": .id(first.id),
            "page": .id(widget.id), "pageGeneration": .id(try #require(widget.generation)), "pageVersion": .int(widget.version),
            "device": .id(main.id), "binding": .id(source.id), "generation": .id(try #require(source.generation)),
            "version": .int(source.version), "timestamp": .int(123), "payload": .string("private")])
        let projected = try history.projectedActivity(area: first.id, device: main.id)
        #expect(projected["recent"]?.list.count == 1)
        #expect(projected["recent"]?.list.first?["payload"] == nil)
        #expect(try history.projectedActivity(area: other.id, device: main.id)["recent"]?.list.isEmpty == true)
        let shared = try history.projectedActivity(area:first.id,device:peer.id)
        #expect(shared["recent"]?.list.first?["originDevice"]?.uuid == main.id)
        #expect(shared["recent"]?.list.first?["payload"] == nil)
        #expect(throws:(any Error).self) { try history.projectedActivity(area:first.id,device:UUID()) }
        try history.bind(source)
        #expect(try history.projectedActivity(area: first.id, device: main.id)["recent"]?.list.isEmpty == true)
        let edit = request([visible, hidden], area: first.id)
        var injection = try #require(visible.objectValue)
        injection["enabled"] = .bool(true)
        for bad in [request([visible, .object(injection)], area: first.id), request([visible, visible], area: first.id),
                    request([hidden], area: other.id), request([row(source, hidden: true)], area: first.id)] {
            await #expect(throws: (any Error).self) {
                try await gateway.manage(bad, device: main.id, service: service)
            }
        }
        #expect(await service.store.snapshot().components.widgetLayout == nil)
        _ = try await gateway.manage(edit, device: main.id, service: service)
        await #expect(throws: (any Error).self) { try await gateway.manage(edit, device: peer.id, service: service) }
        let saved = await service.store.snapshot()
        #expect(saved.contextRevision == before.contextRevision)
        #expect(saved.components.settings == before.components.settings)
        #expect(try CJ.encoding(saved.bindings) == CJ.encoding(before.bindings))
        #expect(saved.components.widgetRevision == 1)
        #expect(saved.components.widgetLayout?[widgets[1].id]?["order"] == .int(0))
        #expect(saved.components.widgetLayout?[widgets[0].id]?["hidden"] == .bool(true))
        let reopened = try await AidesService(host: host)
        let restored = await reopened.store.snapshot()
        #expect(restored.components.widgetLayout == saved.components.widgetLayout)
        try await reopened.store.update { state in try state.bind(source) }
        await #expect(throws: (any Error).self) {
            try await gateway.manage(request([visible], area: first.id, revision: 1), device: peer.id, service: reopened)
        }
        #expect(await reopened.store.snapshot().components.settings == before.components.settings)
    }
}
