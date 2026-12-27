#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// Synthetic, offline, two paired clients of the same workspace. No checkout
/// of a component, signed catalog, account or UI session is needed.
struct ActivationFeatureSwitchTests {
    private static func package() -> LocalImport {
        let manifest = #"""
        {"id":"records","name":"Records","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
         "connectors":[{"id":"records","name":"Records","entry":"connector/records.json"}],
         "views":[{"id":"panel","name":"Panel","entry":"views/panel.json","requires":["connector:records"]}]}
        """#
        let connector = #"""
        {"datasets":[{"id":"records","name":"Records","version":1,"collections":[{"id":"rows",
            "schema":{"type":"object","properties":{"title":{"type":"string"}}}}]}],
         "operations":[
            {"id":"list","name":"List","effects":["read"],"availability":["view","agent","script"],
             "input":{"type":"object"},"output":{"type":"object"},
             "execution":{"adapter":"storage","slot":"records","action":"list","collection":"rows"}},
            {"id":"save","name":"Save","effects":["create"],"availability":["view","agent"],
             "input":{"type":"object"},"output":{"type":"object"},
             "execution":{"adapter":"storage","slot":"records","action":"commit","collection":"rows"}},
            {"id":"summary","name":"Summary","effects":["read"],"availability":["agent"],
             "input":{"type":"object"},"output":{"type":"object"},
             "execution":{"adapter":"javascript","script":"connector/scripts/report.js","reads":["list"]}}]}
        """#
        let page = #"""
        {"title":"Panel","actions":[{"id":"add","operation":"save"}],
         "dataSources":[{"id":"rows","operation":"list"}],"layout":[{"type":"button","action":"add"}]}
        """#
        return LocalImport(source: "test", files: [
            "component.json": Data(manifest.utf8), "connector/records.json": Data(connector.utf8),
            "views/panel.json": Data(page.utf8),
            "connector/scripts/report.js": Data(#"function main(input,sdk) { return sdk.operations.read("list", {}); }"#.utf8)])
    }

    private struct Review {
        let f: OperationFixture
        let registry: ComponentRegistry
        let base: [String:CJ]

        init(_ fixture: OperationFixture) async throws {
            let registry = ComponentRegistry(workspace: fixture.service.host.directory, testImports: true)
            try await fixture.service.store.update {
                try registry.install(ActivationFeatureSwitchTests.package(), state: &$0)
                $0.contextRevision = 0
            }
            let state = await fixture.service.store.snapshot()
            let package = try #require(state.installed?.values.first)
            self.f = fixture
            self.registry = registry
            self.base = [
                "activationVersion": .int(1), "area": .id(try #require(fixture.chat.areaID)),
                "workspaceID": .id(try #require(state.workspaceID)), "installation": .string(package.storageKey),
                "generation": .id(try #require(package.generation)), "version": .string(package.manifest.version),
                "hostCapabilities": HostCapability.advertisement,
                "presentationVersions": .array(NativePresentation.supported.map(CJ.int))
            ]
        }

        func request(_ state: ServerState, operations: [String]? = nil, panel: Bool? = nil,
                     binding: ComponentBinding? = nil) -> CJ {
            var intent: [String:CJ] = ["repair": .bool(true)]
            if let operations { intent["operations"] = .object(["records": .array(operations.map(CJ.string))]) }
            if let panel { intent["enabled"] = .object(["view:panel": .bool(panel)]) }
            if let binding {
                intent["bindings"] = .object(["connector:records": .object([
                    "id": .id(binding.id), "version": .int(binding.version)
                ])])
            }
            var fields = base
            fields["action"] = .string("activationPreview")
            fields["intent"] = .object(intent)
            fields["revision"] = .int(state.contextRevision ?? 0)
            return .object(fields)
        }

        @discardableResult
        func save(_ operations: [String]? = nil, panel: Bool? = nil, device: UUID? = nil,
                  binding: ComponentBinding? = nil) async throws -> CJ {
            let state = await f.service.store.snapshot()
            let input = request(state, operations: operations, panel: panel, binding: binding)
            let gateway = OperationGateway(registry: registry)
            let actor = device ?? f.peer
            let plan = try await gateway.manage(input, device: actor, service: f.service)
            var fields = try #require(input.objectValue)
            fields["action"] = .string("activate")
            fields["requestID"] = .id(UUID())
            fields["digest"] = plan["digest"]
            let payload = CJ.object(fields)
            let result = try await gateway.manage(payload, device: actor, service: f.service)
            let replay = try await gateway.manage(payload, device: actor, service: f.service)
            #expect(replay == result)
            return result
        }

        func connector(_ state: ServerState, operations: [String]? = nil) throws -> CJ {
            let plan = try state.activationPreview(request(state, operations: operations), registry: registry, device: f.peer)
            return try #require(plan["entries"]?.list.first { $0["kind"] == .string("connector") })
        }
    }

    @Test func targetedEditSupportComesFromTheHostInBothCatalogAndReview() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let w = try await Review(f)
        try await w.save()
        let gateway = OperationGateway(registry: w.registry)
        let state = await f.service.store.snapshot()
        let request = w.request(state, operations: ["list"])
        let area = try #require(w.base["area"])
        for device in [f.owner, f.peer] {
            let catalog = try await gateway.manage(.object(["action": .string("catalog"), "area": area]),
                                                   device: device, service: f.service)
            let plan = try await gateway.manage(request, device: device, service: f.service)
            #expect(catalog["activationVersion"] == .int(1))
            #expect(catalog["featureSwitchVersion"] == .int(1))
            #expect(plan["featureSwitchVersion"] == .int(1))
            var forged = try #require(request.objectValue)
            forged["featureSwitchVersion"] = .int(1)
            await #expect(throws: (any Error).self) {
                try await gateway.manage(.object(forged), device: device, service: f.service)
            }
        }
        let after = await f.service.store.snapshot()
        #expect(after.contextRevision == state.contextRevision)
    }

    @Test func finalOperationOffAndExplicitResumePreservesDataAndRechecksTheLinkedPage() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let w = try await Review(f)
        try await w.save()
        let start = await f.service.store.snapshot()
        let source = try #require(start.bindings?.first { $0.kind == .connector })
        let page = try #require(start.bindings?.first { $0.kind == .view })
        let data = try #require(start.components.datasets.keys.first)
        let receipt = UUID()
        func write(_ page: ComponentBinding, request: UUID) -> CJ {
            .object(["action": .string("invoke"), "binding": .id(page.id), "version": .int(page.version),
                     "area": .id(page.area), "requestID": .id(request), "operation": .string("save"),
                     "readOnly": .bool(false), "input": .object(["revision": .int(0), "records": .array([
                        .object(["id": .string("two"), "title": .string("Needs approval")])
                     ])])])
        }
        try await f.service.store.update { state in
            state.components.datasets[data]?.records["rows"] = [
                .object(["id": .string("one"), "title": .string("Keep"), "version": .int(1)])
            ]
        }
        let pending = try await f.service.invokePage(write(page, request: receipt), device: f.peer)
        #expect(pending["status"] == .string("waiting"))
        try await w.save(["list"], device: f.owner)
        let limited = await f.service.store.snapshot()
        #expect(limited.components.settings[source.id]?["operations"] == .array([.string("list")]))
        #expect(limited.components.receipts[receipt]?["status"] == .string("denied"))
        #expect(limited.components.receipts[receipt]?["payload"] == nil)
        let limitedPage = try limited.activeBinding(page.id)
        await #expect(throws: ComponentAdapterError.denied) {
            try await f.service.invokePage(write(limitedPage, request: UUID()), device: f.peer)
        }
        try await w.save([])
        let off = await f.service.store.snapshot()
        #expect(throws: (any Error).self) { try off.activeBinding(source.id) }
        #expect(throws: (any Error).self) { try off.pageConnector(off.activeBinding(page.id)) }
        let projection = try off.activationPreview(w.request(off), registry: w.registry, device: f.owner)
        let blocked = try #require(projection["entries"]?.list.first { $0["kind"] == .string("view") })
        #expect(blocked["reason"] == .string("dependency"))
        #expect(blocked["dependencies"] == .array([.string("connector:records")]))
        let previous = try w.connector(off)
        #expect(previous["canResume"] == .bool(true))
        #expect(previous["selected"] == .array([]))
        try await w.save()
        let unchanged = await f.service.store.snapshot()
        #expect(throws: (any Error).self) { try unchanged.activeBinding(source.id) }
        #expect(try w.connector(unchanged, operations: ["list"])["restoring"] == .bool(true))
        let result = try await w.save(["list"], device: f.owner)
        #expect(result["datasets"] == .array([]))
        let restored = try #require(try StateStore<ServerState>.readExisting(directory: w.registry.workspace))
        let live = try restored.activeBinding(source.id)
        #expect(live.generation != source.generation && live.version == source.version + 3)
        #expect(try restored.pageConnector(restored.activeBinding(page.id)).id == source.id)
        #expect(restored.components.settings[source.id]?["operations"] == .array([.string("list")]))
        #expect(restored.components.settings[source.id]?["slots"] == start.components.settings[source.id]?["slots"])
        #expect(restored.components.datasets.count == 1)
        #expect(restored.components.datasets[data]?.records["rows"]?.first?["title"] == .string("Keep"))
        #expect(restored.components.receipts[receipt]?["status"] == .string("denied"))
        #expect(restored.components.rules.isEmpty)
        try await w.save(["list", "save"])
        let current = await f.service.store.snapshot()
        let confirmedPage = try current.activeBinding(page.id)
        let freshApproval = try await f.service.invokePage(write(confirmedPage, request: UUID()), device: f.owner)
        #expect(freshApproval["status"] == .string("waiting"))
        let final = await f.service.store.snapshot()
        #expect(final.components.datasets[data]?.records["rows"]?.count == 1)
    }

    @Test func pageRemainsOffUntilDirectlyRequestedAndRetiredGrantsCannotResume() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let w = try await Review(f)
        try await w.save()
        try await w.save(panel: false)
        let prior = await f.service.store.snapshot()
        let page = try #require(prior.bindings?.first { $0.kind == .view })
        #expect(!page.enabled)
        try await w.save([])
        let off = await f.service.store.snapshot()
        let source = try #require(off.bindings?.first { $0.kind == .connector })
        let i = try #require(off.bindings?.firstIndex { $0.id == source.id })
        for issue in ["retired", "expired", "scope", "revoked", "cloud"] {
            var state = off
            var settings = try #require(state.components.settings[source.id]?.objectValue)
            switch issue {
            case "retired": state.bindings?[i].generation = UUID()
            case "expired": settings["expires"] = .int(1)
            case "scope": state.bindings?[i].projects = [f.project.id]
            case "revoked": settings["slots"] = .object([:])
            default: state.bindings?[i].eligible = true
            }
            state.components.settings[source.id] = .object(settings)
            #expect(try w.connector(state)["canResume"] != .bool(true))
            #expect(try w.connector(state, operations: ["list"])["status"] != .string("ready"))
        }
        try await w.save(["list"], device: f.owner)
        let partial = await f.service.store.snapshot()
        #expect(throws: (any Error).self) { try partial.activeBinding(page.id) }
        try await w.save(panel: true)
        let restored = await f.service.store.snapshot()
        #expect(try restored.pageConnector(restored.activeBinding(page.id)).id == source.id)
        #expect(restored.components.settings[source.id]?["operations"] == .array([.string("list")]))
    }

    @Test func revokingTheLastDependencyRetiresTheGrantWithoutForgettingOtherChoices() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let w = try await Review(f)
        try await w.save()
        let initial = await f.service.store.snapshot()
        let original = try #require(initial.bindings?.first { $0.kind == .connector })
        let plan = try w.connector(initial, operations: ["summary"])
        #expect(plan["shouldDisable"] == .bool(true))
        #expect(plan["reason"] == .string("dependency"))
        try await w.save(["summary"])
        let suspended = await f.service.store.snapshot()
        #expect(suspended.components.settings[original.id]?["operations"] == .array([]))
        #expect(throws: (any Error).self) { try suspended.activeBinding(original.id) }
        #expect(try w.connector(suspended)["selected"] == .array([.string("summary")]))
        try await w.save()
        let unchanged = await f.service.store.snapshot()
        #expect(throws: (any Error).self) { try unchanged.activeBinding(original.id) }
        try await w.save([], device: f.owner)
        let cleared = await f.service.store.snapshot()
        #expect(try w.connector(cleared)["selected"] == .array([]))
        try await w.save(["list"])
        let resumed = await f.service.store.snapshot()
        #expect(resumed.components.settings[original.id]?["operations"] == .array([.string("list")]))
    }

    @Test func retiredPauseCannotUndoMigratedChoicesAndRepairCannotReopenThePage() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let w = try await Review(f)
        let initial = try await w.save()
        let before = await f.service.store.snapshot()
        let source = try #require(before.bindings?.first { $0.kind == .connector })
        let page = try #require(before.bindings?.first { $0.kind == .view })
        try await f.service.store.update { state in
            let retired = try state.disablePausedFeatures(in: source.area, installation: source.component)
            _ = state.suspendComponentWork(Set(retired.keys), retired: retired)
            state.contextRevision = (state.contextRevision ?? 0) + 1
            state.revise()
        }
        let off = try #require(try StateStore<ServerState>.readExisting(directory: w.registry.workspace))
        let requestID = try initial.identifier("requestID")
        #expect(off.components.activationReceipts?[requestID] == nil)
        #expect(off.components.settings[source.id]?["slots"] == before.components.settings[source.id]?["slots"])
        #expect(off.components.settings[source.id]?["operations"] == .array([]))
        #expect(try w.connector(off)["selected"] == .array([]))
        #expect(try w.connector(off)["canResume"] == .bool(true))
        let stale = w.request(off, operations: ["list"], binding: source)
        #expect(throws: (any Error).self) {
            try off.activationPreview(stale, registry: w.registry, device: f.peer)
        }
        var pause = w.base.filter { ["workspaceID", "area", "installation", "generation"].contains($0.key) }
        pause["action"] = .string("componentEnabled")
        pause["revision"] = .int(try #require(off.contextRevision))
        let gateway = OperationGateway(registry: w.registry)
        for enabled in [false, true] {
            pause["enabled"] = .bool(enabled)
            await #expect(throws: (any Error).self) {
                try await gateway.manage(.object(pause), device: f.peer, service: f.service)
            }
        }
        let unchanged = await f.service.store.snapshot()
        #expect(unchanged.contextRevision == off.contextRevision)
        try await w.save()
        let repaired = await f.service.store.snapshot()
        #expect(repaired.bindings?.allSatisfy { !$0.enabled } == true)
        try await w.save(["list"], device: f.owner)
        let partial = await f.service.store.snapshot()
        #expect(try partial.activeBinding(source.id).version == source.version + 2)
        #expect(partial.components.settings[source.id]?["operations"] == .array([.string("list")]))
        #expect(throws: (any Error).self) { try partial.activeBinding(page.id) }
        try await w.save(panel: true, device: f.peer)
        let restored = await f.service.store.snapshot()
        #expect(try restored.pageConnector(restored.activeBinding(page.id)).id == source.id)
        #expect(restored.components.settings[source.id]?["operations"] == .array([.string("list")]))
        #expect(restored.components.datasets.count == 1)
    }

    @Test func editingOneFeatureCannotOptIntoUnrelatedLegacyPages() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let w = try await Review(f)
        try await w.save()
        try await f.service.store.update { state in
            state.bindings?.removeAll { $0.kind == .view }
            state.components.activationChoices = nil
        }
        let edited = try await w.save(["list"])
        #expect(edited["bindings"]?.list.count == 1)
        let current = await f.service.store.snapshot()
        #expect(current.bindings?.contains { $0.kind == .view } == false)
        // An explicit subsequent repair can still fill that gap.
        let repaired = try await w.save()
        #expect(repaired["bindings"]?.list.contains { $0["kind"] == .string("view") } == true)
    }

    @Test func independentSourceFailuresUseTheCorrectPerOperationRemedy() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let w = try await Review(f)
        let state = await f.service.store.snapshot()
        let package = try #require(state.installed?.values.first)
        let folder: CJ = .object(["id": .string("status"), "execution": .object(["adapter": .string("cli")])])
        let account: CJ = .object(["id": .string("account"), "connection": .string("account"),
                                   "execution": .object(["adapter": .string("http")])])
        let source = try state.activationSource(w.request(state), device: f.peer, package: package, entry: "records",
            definition: .object(["operations": .array([folder, account])]), existing: nil, operations: ["status", "account"])
        #expect(source?["reasons"]?["status"] == .string("directory"))
        #expect(source?["reasons"]?["account"] == .string("account"))
    }

    @Test func sameEntryDoesNotGrantAChoiceOfAnotherBinding() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let w = try await Review(f)
        try await w.save()
        let start = await f.service.store.snapshot()
        let original = try #require(start.bindings?.first { $0.kind == .connector })
        let page = try #require(start.bindings?.first { $0.kind == .view })
        let other = try await f.service.store.update { state -> UUID in
            let id = try state.saveBinding(.object([
                "area": .id(original.area), "installation": .string(original.component), "entry": .string(original.entry),
                "kind": .string("connector"), "operations": .array([.string("list")]),
                "slots": try #require(state.components.settings[original.id]?["slots"])
            ]), registry: w.registry, device: f.owner)
            state.revise()
            return id
        }
        let current = await f.service.store.snapshot()
        #expect(try w.connector(current, operations: [])["reason"] == .string("binding"))
        let second = try current.activeBinding(other)
        try await w.save([], binding: second)
        let changed = await f.service.store.snapshot()
        #expect(try changed.pageConnector(changed.activeBinding(page.id)).id == original.id)
        #expect(throws: (any Error).self) { try changed.activeBinding(other) }
        let stale = w.request(changed, operations: ["list"], binding: second)
        #expect(throws: (any Error).self) { try changed.activationPreview(stale, registry: w.registry, device: f.owner) }
        let off = try #require(changed.bindings?.first { $0.id == other })
        try await w.save(["list"], binding: off)
        let final = await f.service.store.snapshot()
        #expect(try final.activeBinding(original.id).version == original.version)
        #expect(try final.pageConnector(final.activeBinding(page.id)).id == original.id)
        #expect(try final.activeBinding(other).version == second.version + 2)
    }
}
#endif
