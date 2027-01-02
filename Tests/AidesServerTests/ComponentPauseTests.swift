import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ComponentPauseTests {
    @Test func memberMigrationRetiresOnlySelectedAuthorityAndDoesNotRestoreOldChoices() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var f = try LookupFixture(root)
        let primary = try #require(f.state.installed?.values.first)
        let key = primary.storageKey
        let area = try #require(f.pin.scope.areaID)
        let sibling = Area(name: "Other", icon: .book, sortOrder: 1)
        f.state.app.areas.append(sibling)
        let elsewhere = ComponentBinding(area: sibling.id, component: key, kind: .skill, entry: "review-spec")
        try f.state.bind(elsewhere)
        // Even an identical manifest ID belongs to a different installation.
        try f.registry.install(LocalImport(at: ComponentTests.library), state: &f.state)
        let duplicate = try #require(f.state.installed?.keys.first { $0 != key })
        let peer = ComponentBinding(area: area, component: duplicate, kind: .skill, entry: "review-spec")
        try f.state.bind(peer)
        let connector = try #require(f.state.bindings?.first { $0.kind == .connector })
        var disabled = ComponentBinding(area: area, component: key, kind: .connector, entry: "documents")
        disabled.enabled = false
        try f.state.bind(disabled)
        let workspace = try #require(f.state.workspaceID)
        let base: [String:CJ] = ["area": .id(area), "workspaceID": .id(workspace),
            "installation": .string(key), "generation": .id(try #require(primary.generation))]
        let registry = f.registry
        let gateway = OperationGateway(registry: registry)
        func change(_ action: String) throws {
            var fields = base
            fields["action"] = .string(action)
            try f.state.editAreaComponents(.object(fields), registry: registry)
        }
        let pending = UUID(), sent = UUID(), other = UUID()
        for (id, grant, status) in [(pending, connector.id, "waiting"), (sent, connector.id, "dispatching"),
                                    (other, peer.id, "waiting")] {
            f.state.components.receipts[id] = .object(["status": .string(status), "binding": .id(grant),
                                                       "payload": .string("synthetic")])
        }
        let legacyEpoch = UUID()
        f.state.components.memberPauses = [area:[key:.init(paused:true, epoch:legacyEpoch)]]
        try f.state.migratePausedComponents(registry: registry)
        #expect(f.state.components.memberPauses == nil)
        #expect(f.state.componentEpoch(connector) != legacyEpoch)
        #expect(throws: (any Error).self) { try f.state.activeBinding(connector.id) }
        try f.state.requireMember(key, in: area)
        #expect(try gateway.inventory(f.state, device:f.pin.deviceID).documents.isEmpty)
        #expect(f.state.documentReader(f.first, requested:nil, permission:"search") == nil)
        #expect(try f.state.activeBinding(elsewhere.id).component == key)
        #expect(try f.state.activeBinding(peer.id).component == duplicate)
        #expect(f.state.componentEpoch(peer) == nil && f.state.componentEpoch(elsewhere) == nil)
        #expect(f.state.components.receipts[pending]?["status"] == .string("denied"))
        #expect(f.state.components.receipts[sent]?["status"] == .string("unknown"))
        #expect(f.state.components.receipts[sent]?["payload"] == nil)
        #expect(f.state.components.receipts[other]?["status"] == .string("waiting"))
        let areaCatalog = try f.state.componentCatalog(.object(["area": .id(area)]))
        let selected = try #require(areaCatalog["installations"]?.list.first { $0["id"] == .string(key) })
        #expect(areaCatalog["areaEnabled"] == .bool(true) && areaCatalog["componentPause"] == nil)
        #expect(selected["pausedComponentAreas"]?.strings == [])
        let row = try #require(areaCatalog["bindings"]?.list.first { $0["id"] == .id(connector.id) })
        #expect(row["enabled"] == .bool(false) && row["configuredEnabled"] == .bool(false))
        let global = try f.state.componentCatalog(.object([:]))
        #expect(global["installations"]?.list.first { $0["id"] == .string(key) }?["pausedMemberAreas"]?.strings == [])
        let epoch = try #require(f.state.componentEpoch(connector))
        try change("join")
        #expect(f.state.componentEpoch(connector) == epoch)
        #expect(throws: (any Error).self) { try f.state.activeBinding(connector.id) }
        var reopened = try #require(f.state.bindings?.first { $0.id == connector.id })
        reopened.enabled = true
        try f.state.bind(reopened)
        #expect(try f.state.activeBinding(connector.id).version > connector.version)
        #expect(try gateway.inventory(f.state, device:f.pin.deviceID).documents.count == 2)
        var expired = f.state
        expired.components.settings[connector.id] = .object(["expires":.int(1)])
        #expect(try gateway.inventory(expired, device:f.pin.deviceID).documents.isEmpty)
        #expect(f.state.bindings?.first { $0.id == disabled.id }?.enabled == false)
        #expect(throws: (any Error).self) { try f.state.activeBinding(disabled.id) }
        let original = try gateway.runCatalog(for: f.pin, in: f.state, local: true, checking: nil).1
        #expect(original.skills.isEmpty && original.resources.isEmpty)
        var fresh = f.pin
        fresh.basis = nil
        fresh.basisVersion = nil
        try fresh.freeze(work: f.work, model: f.model, in: f.state)
        #expect(fresh.basis?.epoch(for: connector) == epoch)
        #expect(fresh.basis?.epoch(for: peer) == nil)
        f.state.context.requests[f.work.id] = fresh
        #expect(try !gateway.runCatalog(for: fresh, in: f.state, local: true, checking: nil).1.resources.isEmpty)
        // Simulate restoring identical metadata. The epoch alone must keep
        // this already frozen request from using a later grant.
        var stale = f.state
        stale.rotateComponentEpoch(key, in: area)
        #expect(try gateway.runCatalog(for: fresh, in: stale, local: true, checking: nil).1.resources.isEmpty)
        let previous = f.state.componentEpoch(connector)
        try change("leave")
        try change("join")
        let rejoined = try #require(f.state.componentEpoch(connector))
        #expect(previous != rejoined && rejoined != f.state.components.areaEpochs?[area])
        #expect(throws: (any Error).self) { try f.state.activeBinding(connector.id) }
        #expect(f.state.documents?.contains { $0.id == f.first.id } == true)
        f.state.uninstallComponent(key)
        #expect(f.state.components.memberEpochs?[area]?[key] == nil)
        #expect(try f.state.activeBinding(peer.id).component == duplicate)
    }

    @Test func threeClientsStaleWritesRestartAndAutomationRecovery() async throws {
        let f = try await AutomationAuthorizationTests.Fixture()
        defer { f.dispose() }
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: f.service.host.directory))
        let eventID = UUID()
        let id = try await f.service.store.update { state in
            state.migrateComponentMembership()
            try state.editAutomation(.object(f.request), device: f.creator.id)
            let id = try #require(state.components.rules.keys.first)
            try state.editAutomation(.object(f.record), device: f.creator.id)
            _ = try state.enqueueAutomation(.object(["action":.string("runRule"), "rule":.id(id),
                "requestID":.id(eventID)]), device: f.host.id, now: .now)
            return id
        }
        let before = await f.service.store.snapshot()
        let generation = try #require(before.installed?[f.binding.component]?.generation)
        let request: [String:CJ] = ["action":.string("componentEnabled"), "enabled":.bool(false),
            "workspaceID":.id(f.workspace), "area":.id(f.binding.area), "installation":.string(f.binding.component),
            "generation":.id(generation), "revision":.int(try #require(before.contextRevision))]
        for field in ["workspaceID", "area", "installation", "generation", "revision", "enabled", "unexpected"] {
            let forged = CJ.object(request.merging([field: .id(UUID())]) { _,v in v })
            await #expect(throws: (any Error).self) {
                try await gateway.manage(forged, device: f.creator.id, service: f.service)
            }
        }
        await #expect(throws: (any Error).self) {
            try await gateway.manage(.object(request), device: UUID(), service: f.service)
        }
        async let first = try? gateway.manage(.object(request), device: f.creator.id, service: f.service)
        async let second = try? gateway.manage(.object(request), device: f.host.id, service: f.service)
        let responses = await [first, second]
        #expect(responses.compactMap { $0 }.isEmpty)
        let unchanged = await f.service.store.snapshot()
        #expect(unchanged.contextRevision == before.contextRevision && unchanged.app.revision == before.app.revision)
        try await f.service.store.update { state in
            state.components.pausedAreas = [f.binding.area]
            try state.migratePausedComponents(registry: gateway.registry)
            try state.editContext(try #require(before.contextRevision), device: f.host.id)
        }
        let restored = try await AidesService(host: f.service.host)
        let paused = await restored.store.snapshot()
        #expect(throws: (any Error).self) { try paused.activeBinding(f.binding.id) }
        #expect(paused.components.rules.count == 2)
        let catalog = try await gateway.manage(.object(["action":.string("catalog"), "area":.id(f.binding.area)]),
                                               device:f.manager.id, service:restored)
        #expect(catalog["areaEnabled"] == .bool(true))
        for raw in paused.components.rules.values {
            let rule = try paused.automation(raw)
            #expect(!rule.enabled && rule.pending.isEmpty && rule.current == nil && rule.spent == 0)
            #expect(!rule.due(in: paused, now: Int.max))
            #expect(!paused.noticeDue(rule, now: Int.max))
            #expect(paused.automationProjection(raw)?["status"] == .string("paused"))
        }
        let run = CJ.object(["action":.string("runRule"), "rule":.id(id), "requestID":.id(eventID)])
        await #expect(throws: (any Error).self) { try await restored.triggerAutomation(run, device:f.manager.id) }
        var resume = request
        resume["enabled"] = .bool(true)
        await #expect(throws: (any Error).self) {
            try await gateway.manage(.object(resume), device:f.manager.id, service:restored)
        }
        resume["revision"] = catalog["revision"]
        await #expect(throws: (any Error).self) {
            try await gateway.manage(.object(resume), device:f.manager.id, service:restored)
        }
        let after = await restored.store.snapshot()
        #expect(try TaskBasis.fingerprint(after.bindings) == TaskBasis.fingerprint(paused.bindings))
        #expect(after.components.settings == paused.components.settings)
        #expect(after.components.rules == paused.components.rules)
        let next = CJ.object(["action":.string("runRule"), "rule":.id(id), "requestID":.id(UUID())])
        await #expect(throws: (any Error).self) { try await restored.triggerAutomation(next, device:f.host.id) }
    }

    @Test func automaticUpdatePreservesDisabledFeatureAndRejectsOldGeneration() async throws {
        let f = try await ComponentUpdateTests.Fixture()
        defer { f.dispose() }
        let package = try await f.install("Aides-Project/comp-writing")
        try await f.join(package)
        try await f.perform("bind", ["binding": .object(["area": .id(f.area.id), "kind": .string("skill"),
            "entry": .string("example"), "installation": .string(package.storageKey)])])
        let before = await f.service.store.snapshot()
        var fields: [String:CJ] = ["workspaceID": .id(try #require(before.workspaceID)), "area": .id(f.area.id),
            "installation": .string(package.storageKey), "generation": .id(try #require(package.generation)),
            "enabled": .bool(false)]
        try await f.service.store.update { state in
            state.components.memberPauses = [f.area.id:[package.storageKey:.init(paused: true, epoch: UUID())]]
            try state.migratePausedComponents(registry: f.gateway.registry)
            try state.editContext(try #require(before.contextRevision), device: f.device.id)
        }
        let migrated = await f.service.store.snapshot()
        let closed = try #require(migrated.bindings?.first)
        #expect(!closed.enabled)
        try await f.remote.publish("1.0.1")
        #expect(try await f.check().first?["status"] == .string("installed"))
        let updated = await f.service.store.snapshot()
        #expect(updated.installed?[package.storageKey]?.generation != package.generation)
        #expect(updated.componentEpoch(closed) == migrated.componentEpoch(closed))
        fields["enabled"] = .bool(true)
        await #expect(throws: (any Error).self) { try await f.perform("componentEnabled", fields) }
        fields["generation"] = .id(try #require(updated.installed?[package.storageKey]?.generation))
        await #expect(throws: (any Error).self) { try await f.perform("componentEnabled", fields) }
        let after = await f.service.store.snapshot()
        #expect(after.bindings?.first { $0.id == closed.id }?.enabled == false)
        #expect(throws: (any Error).self) { try after.activeBinding(closed.id) }
    }
}

extension ComponentPauseTests {
    @Test func pairedViewAndWidgetRejectStaleReadsAfterMigrationAndRebinding() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let area = try #require(f.chat.areaID)
        let registry = ComponentRegistry(workspace: f.service.host.directory)
        let gateway = OperationGateway(registry: registry)
        let manifest = #"""
        {"id":"counts","name":"Counts","schemaVersion":1,"minAidesVersion":"0.5.0","version":"1.0.0",
         "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}],
         "views":[{"id":"panel","name":"Panel","entry":"views/panel.json","requires":["connector:source"]}],
         "widgets":[{"id":"card","name":"Card","entry":"widgets/card.json","requires":["connector:source"]}]}
        """#
        let definition = #"""
        {"operations":[{"id":"recent","name":"Recent","effects":["read"],"availability":["widget","view"],
          "input":{"type":"object"},"output":{"type":"object"},
          "execution":{"adapter":"storage","action":"list","collection":"rows"}}],
         "datasets":[{"id":"counts","name":"Counts","version":1,"collections":[{"id":"rows","schema":{"type":"object"}}]}]}
        """#
        let page = #"""
        {"title":"Recent","dataSources":[{"id":"items","operation":"recent","input":{}}],
         "layout":[{"type":"text","text":"Example"}]}
        """#
        let fixture = LocalImport(source:"test", files:["component.json":Data(manifest.utf8),
            "connector/source.json":Data(definition.utf8), "widgets/card.json":Data(page.utf8),
            "views/panel.json":Data(page.utf8)])
        try await f.service.store.update { state in
            try registry.install(fixture, state: &state)
            let key = CJ.string(try #require(state.installed?.keys.first))
            let result = try state.editDataset(.object(["action":.string("createDataset"), "installation":key,
                "area":.id(area), "entry":.string("source"), "name":.string("Synthetic")]), in:registry)
            let source = try state.saveBinding(.object(["installation":key, "area":.id(area), "kind":.string("connector"),
                "entry":.string("source"), "operations":.array([.string("recent")]),
                "dataset":try #require(result["dataset"])]), registry:registry, device:f.owner)
            for (kind, entry) in [("widget","card"), ("view","panel")] {
                try state.saveBinding(.object(["installation":key, "area":.id(area), "kind":.string(kind),
                    "entry":.string(entry), "connector":.id(source)]), registry:registry, device:f.owner)
            }
            state.migrateComponentMembership()
        }
        let before = await f.service.store.snapshot()
        let package = try #require(before.installed?.values.first)
        let pages = try #require(before.bindings?.filter { $0.kind != .connector })
        #expect(pages.count == 2)
        func read(_ page: ComponentBinding) async throws -> CJ {
            try await f.service.invokePage(.object(["action":.string("invoke"), "binding":.id(page.id),
                "version":.int(page.version), "area":.id(area), "operation":.string("recent"),
                "requestID":.id(UUID()), "readOnly":.bool(true), "input":.object([:])]), device:f.peer)
        }
        for page in pages { #expect(try await read(page)["status"] == .string("ok")) }
        let uncertain = UUID()
        let view = try #require(pages.first { $0.kind == .view })
        let connector = try before.pageConnector(view)
        let widget = try #require(pages.first { $0.kind == .widget })
        let readOperation = try #require(package.definition(connector)?["operations"]?.list.first)
        let initialRead = try WidgetReads.key(page:widget, connector:connector,
            operation:readOperation, input:.object([:]), state:before)
        var newEpochOnly = before
        newEpochOnly.rotateComponentEpoch(package.storageKey, in:area)
        let separateRead = try WidgetReads.key(page:widget, connector:connector,
            operation:readOperation, input:.object([:]), state:newEpochOnly)
        #expect(initialRead != separateRead)
        try await f.service.store.update { state in
            state.components.receipts[uncertain] = .object([
                "source": .string("view"), "device": .id(f.peer), "status": .string("dispatching"),
                "page": .id(view.id), "area": .id(area), "pageVersion": .int(view.version),
                "pageGeneration": .id(try #require(view.generation)), "binding": .id(connector.id),
                "generation": .id(try #require(connector.generation)), "version": .int(connector.version),
                "operation": .string("recent"), "timestamp": .int(123), "payload": .string("private")
            ])
        }
        try await f.service.store.update { state in
            state.components.memberPauses = [area:[package.storageKey:.init(paused:true,epoch:UUID())]]
            try state.migratePausedComponents(registry: registry)
            try state.editContext(try #require(state.contextRevision), device:f.owner)
        }
        for page in pages { await #expect(throws: (any Error).self) { try await read(page) } }
        let current = await f.service.store.snapshot()
        let warnings = try current.componentPending(area:area, device:f.owner)
        let row = try #require(warnings["items"]?.list.first { $0["binding"] == .id(view.id) })
        #expect(row["status"] == .string("unknown") && row["payload"] == nil && row["review"] == nil)
        #expect(row["id"] == nil)
        #expect(row["version"] == .int(view.version + 1))
        #expect(current.components.receipts[uncertain]?["pageVersion"] == .int(view.version))
        for id in [view.id, connector.id] {
            var changed = current
            let index = try #require(changed.bindings?.firstIndex { $0.id == id })
            changed.bindings?[index].generation = UUID()
            #expect(try changed.componentPending(area:area, device:f.owner)["items"]?.list.isEmpty == true)
            changed = current
            changed.components.settings[id] = .object(["expires":.int(1)])
            #expect(try changed.componentPending(area:area, device:f.owner)["items"]?.list.isEmpty == true)
        }
        #expect(throws: (any Error).self) {
            try current.pageReceipt(uncertain, payload:.object(["binding":.id(view.id), "area":.id(area),
                "version":.int(view.version + 1)]), device:f.peer)
        }
        // Enabling just the source grants neither page. Reopen each
        // independently with its own new version against the current source.
        func enable(_ binding: ComponentBinding) async throws {
            let latest = await f.service.store.snapshot()
            let closed = try #require(latest.bindings?.first { $0.id == binding.id })
            var fields: [String:CJ] = ["id": .id(binding.id), "area": .id(area),
                "installation": .string(package.storageKey), "kind": .string(binding.kind.rawValue),
                "entry": .string(binding.entry), "version": .int(closed.version), "enabled": .bool(true)]
            if binding.kind == .connector {
                fields["dataset"] = before.components.settings[connector.id]?["dataset"]
                fields["operations"] = .array([.string("recent")])
            } else { fields["connector"] = .id(connector.id) }
            let request = CJ.object(["action": .string("bind"), "binding": .object(fields),
                "revision": .int(try #require(latest.contextRevision)), "hostCapabilities": HostCapability.advertisement])
            _ = try await gateway.manage(request, device:f.owner, service:f.service)
        }
        try await enable(connector)
        let sourceOnly = await f.service.store.snapshot()
        for page in pages {
            #expect(throws: (any Error).self) { try sourceOnly.activeBinding(page.id) }
            try await enable(page)
            await #expect(throws: (any Error).self) { try await read(page) }
            let reopened = try await f.service.store.snapshot().activeBinding(page.id)
            #expect(reopened.version > page.version + 1)
            #expect(try await read(reopened)["status"] == .string("ok"))
        }
        let rebound = await f.service.store.snapshot()
        #expect(try rebound.componentPending(area:area, device:f.owner)["items"]?.list.isEmpty == true)
        #expect(rebound.components.receipts[uncertain]?["status"] == .string("unknown"))
        #expect(rebound.components.receipts[uncertain]?["payload"] == nil)
    }
}
