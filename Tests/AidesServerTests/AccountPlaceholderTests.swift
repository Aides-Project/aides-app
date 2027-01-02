#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct AccountPlaceholderTests {
    @Test func widgetLayoutIsIndependentOfAccountUseAndCrossAreaClaims() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let registry = ComponentRegistry(workspace:f.service.host.directory)
        let manifest = #"""
        {"id":"counts","name":"Counters","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
         "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}],
         "widgets":[{"id":"card","name":"Card","entry":"widgets/card.json","requires":["connector:source"]}]}
        """#
        let connector = #"""
        {"connections":[{"id":"main","origin":"https://example.org"}],
         "operations":[{"id":"recent","name":"Counts","effects":["read","outbound"],"availability":["widget"],
          "input":{"type":"object"},"output":{"type":"object"},"connection":"main",
          "execution":{"adapter":"http","method":"GET","url":"https://example.org/count"}}]}
        """#
        let widget = #"{"title":"Recent","layout":[{"type":"text","text":"Example"}]}"#
        var state = await f.service.store.snapshot()
        try registry.install(LocalImport(source:"test",files:["component.json":Data(manifest.utf8),
            "connector/source.json":Data(connector.utf8),"widgets/card.json":Data(widget.utf8)]),state:&state)
        let package = try #require(state.installed?.values.first(where: { $0.manifest.id == "counts" }))
        let key = CJ.string(package.storageKey)
        state.components.areaMembers?[f.area.id,default:[]].append(package.storageKey)
        let account = UUID()
        state.components.connections[account] = .object(["id":.id(account),"installation":key,
            "entry":.string("source"),"name":.string("School"),"origin":.string("https://example.org")])
        state.reconcileAccounts()
        try state.saveBinding(.object(["installation":key,"area":.id(f.area.id),"kind":.string("connector"),
            "entry":.string("source"),"connection":.id(account),"operations":.array([.string("recent")])]),registry:registry)
        let source = try #require(state.bindings?.last)
        try state.saveBinding(.object(["installation":key,"area":.id(f.area.id),"kind":.string("widget"),
            "entry":.string("card"),"connector":.id(source.id)]),registry:registry)
        let card = try #require(state.bindings?.last)
        state.contextRevision = 5
        state.accounts.links[account]?.paused = true
        try state.stopConnectionWork([account])
        let current = try #require(state.bindings?.last)
        let fields = state.components.settings
        #expect(current.version > card.version && current.id == card.id)
        #expect(throws:(any Error).self) { try state.activeBinding(card.id) }
        func update(_ area: UUID, version: Int) -> CJ {
            .object(["action":.string("widgetLayout"),"revision":.int(5),"widgetRevision":.int(0),"area":.id(area),
                     "items":.array([.object(["id":.id(card.id),"version":.int(version),"name":.string("Course alerts"),
                                              "size":.string("small"),"hidden":.bool(false)])])])
        }
        #expect(throws:(any Error).self) {
            try state.saveWidgetLayout(update(f.second.id,version:current.version),device:f.remote.id)
        }
        #expect(throws:(any Error).self) {
            try state.saveWidgetLayout(update(f.area.id,version:card.version),device:f.remote.id)
        }
        #expect(throws: (any Error).self) {
            try state.saveWidgetLayout(update(f.area.id,version:current.version),device:f.remote.id)
        }
        state.components.widgetLayout = [card.id: .object(["name": .string("Course alerts"), "size": .string("medium")])]
        state.components.advanceWidgetRevision(to: 1, in: f.area.id)
        #expect(state.components.settings == fields)
        #expect(state.components.widgetLayout?[card.id]?["name"] == .string("Course alerts"))
        #expect(throws:(any Error).self) { try state.activeBinding(card.id) }
        let catalog = try state.componentCatalog(.object(["area":.id(f.area.id)]))
        #expect(catalog["unavailablePages"]?.list == [.id(card.id)])
        let grid = try #require(catalog["widgetGrid"])
        let projection = try #require(grid["items"]?.list.first)
        #expect(projection["binding"] == .id(current.id) && projection["placeholder"] == .bool(true))
        #expect(projection["connection"] == nil && projection["connector"] == nil)
        #expect(grid["areaRevision"] == .int(1))
        let workspace = try #require(state.workspaceID)
        let generation = try #require(package.generation)
        func placement(_ revision: Int, hidden: Bool) -> CJ {
            .object(["action": .string("widgetLayout"), "area": .id(f.area.id), "workspaceID": .id(workspace),
                     "revision": .int(5), "widgetRevision": .int(revision), "areaRevision": .int(revision),
                     "requestID": .id(UUID()), "layoutVersion": .int(3), "columns": .int(4),
                     "items": .array([.object(["id": .string(current.id.uuidString + ":medium"), "binding": .id(current.id), "version": .int(current.version),
                                               "generation": .id(generation), "size": .string("medium"),
                                               "hidden": .bool(hidden),
                                               "row": .int(2), "column": .int(1)])])])
        }
        try state.saveWidgetLayout(placement(1, hidden: false), device: f.remote.id)
        #expect(state.components.widgetLayout?[card.id]?["row"] == .int(2))
        #expect(throws: (any Error).self) { try state.activeBinding(card.id) }
        try state.saveWidgetLayout(placement(2, hidden: true), device: f.owner.id)
        #expect(throws: (any Error).self) {
            try state.saveWidgetLayout(placement(3, hidden: false), device: f.remote.id)
        }
        #expect(state.components.widgetLayout?[card.id]?["hidden"] == .bool(true))
        #expect(state.components.widgetRevision == 3 && state.contextRevision == 5)
        #expect(state.components.settings == fields && state.accounts.links[account]?.paused == true)
        #expect(throws: (any Error).self) { try state.activeBinding(card.id) }
        state.components.pausedAreas = [f.area.id]
        #expect(try state.componentCatalog(.object(["area":.id(f.area.id)]))["unavailablePages"]?.list.isEmpty == true)
        _ = try state.migratePausedComponents(registry:registry)
        #expect(state.components.pausedAreas == nil && state.accounts.links[account]?.paused == true)
        #expect(state.bindings?.first { $0.id == card.id }?.enabled == false)
        #expect(state.components.widgetLayout?[card.id]?["name"] == .string("Course alerts"))
        #expect(try state.componentCatalog(.object(["area":.id(f.area.id)]))["unavailablePages"]?.list.isEmpty == true)
    }

    @Test func pausedAutomationMasksLastResultAndDropsQueuedRuns() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let account = try await f.connect()
        let (grant,_) = try await f.bind(account,in:f.area)
        _ = try await f.manage("automate",["binding":.id(grant.id),"name":.string("Sync"),
            "operation":.string("refresh"),"network":.bool(true),"budget":.int(10),
            "trigger":.string("schedule"),"schedule":.string("14:00"),
            "input":.object([:]),"timeZone":.string("UTC")],as:f.remote.id)
        let current = await f.service.store.snapshot()
        let owner = try #require(current.accounts.links[account.id]?.account)
        let rule = try #require(current.components.rules.keys.first)
        try await f.service.store.update { state in
            var row = try state.automation(#require(state.components.rules[rule]))
            row.result = .object(["count":.int(37)])
            state.components.rules[rule] = try .encoding(row)
        }
        _ = try await f.manage("runRule",["rule":.id(rule),"requestID":.id(UUID())],as:f.remote.id)
        let enabled = try await f.manage("catalog",["area":.id(f.area.id)],as:f.remote.id)
        #expect(enabled["rules"]?.list.first?["result"]?["count"] == .int(37))
        _ = try await f.manage("pauseAccount",["workspaceID":.id(account.workspace),"account":.id(owner),"paused":.bool(true)])
        let paused = try await f.manage("catalog",["area":.id(f.area.id)],as:f.remote.id)
        let overview = try #require(paused["rules"]?.list.first)
        #expect(overview["status"] == .string("paused") && overview["enabled"] == .bool(false))
        #expect(overview["result"] == nil && overview["configuredEnabled"] == .bool(true))
        await #expect(throws:(any Error).self) {
            try await f.manage("runRule",["rule":.id(rule),"requestID":.id(UUID())],as:f.remote.id)
        }
        _ = try await f.manage("pauseAccount",["workspaceID":.id(account.workspace),"account":.id(owner),"paused":.bool(false)])
        let final = await f.service.store.snapshot()
        let restored = try final.automation(#require(final.components.rules[rule]))
        #expect(restored.enabled && restored.pending.isEmpty && restored.current == nil)
        #expect(restored.spent == 0)
    }
}
#endif
