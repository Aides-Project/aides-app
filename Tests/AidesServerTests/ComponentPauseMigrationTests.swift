import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ComponentPauseMigrationTests {
    // No package files are required. A backup with missing packages must
    // still withdraw rights before any repair or update can run.
    private struct Fixture {
        let registry = ComponentRegistry(workspace: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
        let area = Area(name: "One", icon: .book, sortOrder: 0)
        let other = Area(name: "Two", icon: .book, sortOrder: 1)
        let key = UUID().uuidString
        let second = UUID().uuidString
        let paused = UUID()
        let resumed = UUID()
        let oldArea = UUID()

        func original() throws -> ServerState {
            var state = ServerState()
            state.workspaceID = UUID()
            state.app.areas = [area, other]
            let project = Project(name: "P", areaID: area.id)
            state.app.projects = [project]
            let raw = #"{"schemaVersion":1,"id":"sample","name":"Sample","version":"1.0.0","skills":[{"id":"use","name":"Use","entry":"skills/use.md"}]}"#
            let manifest = try JSONDecoder().decode(ComponentManifest.self, from: Data(raw.utf8))
            state.installed = [:]
            for installation in [key, second] {
                state.installed?[installation] = InstalledComponent(manifest: manifest, source: "test", hashes: [:],
                    installation: UUID(uuidString: installation), definitions: [:])
            }
            var first = ComponentBinding(area: area.id, component: key, kind: .skill, entry: "use")
            first.projects = [project.id]
            try state.bind(first)
            try state.bind(ComponentBinding(area: area.id, component: second, kind: .skill, entry: "use"))
            try state.bind(ComponentBinding(area: other.id, component: key, kind: .skill, entry: "use"))
            state.components.areaEpochs = [area.id: oldArea]
            return state
        }
    }

    @Test(arguments: [false, true], [false, true])
    func legacyScopesAreFrozenOnce(whole: Bool, member: Bool) throws {
        let f = Fixture()
        let area = f.area.id
        var state = try f.original()
        state.components.pausedAreas = whole ? [area] : nil
        state.components.memberPauses = [area: [f.key: .init(paused: member, epoch: f.paused)],
                                         f.other.id: [f.key: .init(paused: false, epoch: f.resumed)]]
        let old = try #require(state.bindings)
        let bytes = try AppJSON.encoder().encode(state.components)
        #expect(!String(decoding: bytes, as: UTF8.self).contains("pauseMigrationVersion"))
        state.components = try AppJSON.decoder().decode(ComponentWorkspace.self, from: bytes)
        var replay = state
        let migrated = try state.migratePausedComponents(registry: f.registry)
        #expect(migrated)
        #expect(state.components.pauseMigrationVersion == 1)
        #expect(state.components.pausedAreas == nil && state.components.memberPauses == nil)
        #expect(state.components.areaMembers?[area] == [f.key, f.second].sorted())
        #expect(state.components.areaMembers?[f.other.id] == [f.key])
        #expect((state.components.areaEpochs?[area] != f.oldArea) == whole)
        for binding in old {
            let affected = binding.area == area && (whole || (binding.component == f.key && member))
            let after = try #require(state.bindings?.first { $0.id == binding.id })
            #expect(after.enabled == !affected)
            #expect(after.version == binding.version + (affected ? 1 : 0))
            #expect(after.generation == binding.generation && after.projects == binding.projects)
            let notice = state.components.pauseMigrationNotices?[binding.area]?[binding.component]
            #expect((notice != nil) == affected)
            if affected {
                #expect(state.componentEpoch(binding) != nil)
                #expect(state.componentEpoch(binding) != replay.componentEpoch(binding))
                #expect(throws: (any Error).self) { try state.activeBinding(binding.id) }
            } else {
                #expect(state.componentEpoch(binding) == replay.componentEpoch(binding))
                #expect(try state.activeBinding(binding.id).id == binding.id)
            }
        }
        try replay.migratePausedComponents(registry: f.registry)
        #expect(state.components.pauseMigrationNotices == replay.components.pauseMigrationNotices)
        let epochs = state.components.memberEpochs
        let choices = try TaskBasis.fingerprint(state.components.activationChoices)
        let migratedBytes = try AppJSON.encoder().encode(state.components)
        state.components = try AppJSON.decoder().decode(ComponentWorkspace.self, from: migratedBytes)
        let again = try state.migratePausedComponents(registry: f.registry)
        #expect(!again)
        #expect(state.components.memberEpochs == epochs)
        #expect(try TaskBasis.fingerprint(state.components.activationChoices) == choices)
    }

    @Test func ordinaryWorkspaceAndSubsequentUserEditsStayIntact() throws {
        let f = Fixture()
        var state = try f.original()
        let original = try TaskBasis.fingerprint(state.bindings)
        try state.migratePausedComponents(registry: f.registry)
        #expect(try TaskBasis.fingerprint(state.bindings) == original)
        #expect(state.components.memberEpochs == nil && state.components.areaEpochs?[f.area.id] == f.oldArea)
        #expect(state.components.pauseMigrationNotices == nil && state.components.activationChoices == nil)

        var backup = try f.original()
        backup.components.pausedAreas = [f.area.id]
        try backup.migratePausedComponents(registry: f.registry)
        var first = try #require(backup.bindings?.first)
        first.enabled = true
        try backup.bind(first)
        try backup.recordBindingChoice(first.id)
        let chosen = try TaskBasis.fingerprint(backup.bindings)
        let epoch = backup.componentEpoch(first)
        let changed = try backup.migratePausedComponents(registry: f.registry)
        #expect(!changed)
        #expect(try TaskBasis.fingerprint(backup.bindings) == chosen)
        #expect(backup.componentEpoch(first) == epoch)
        #expect(try backup.activeBinding(first.id).enabled)
        #expect(backup.components.activationChoices?.first { $0.binding == first.id }?.enabled == true)
        #expect(backup.bindings?.first { $0.component == f.second }?.enabled == false)
    }

    @Test func explicitEmptyMembershipAndDatasetsNeverAddMembers() throws {
        let f = Fixture()
        var state = try f.original()
        let area = f.area.id
        state.components.areaMembers = [:]
        state.components.pausedAreas = [area]
        state.bindings?.removeAll { $0.component == f.second }
        let dataset = ComponentDataset(area: area, name: "Retained", definition: ComponentDataset.documents,
                                       manager: UUID(uuidString: f.second))
        state.components.datasets[dataset.id] = dataset
        try state.migratePausedComponents(registry: f.registry)
        #expect(state.components.areaMembers == [:])
        #expect(state.components.pauseMigrationNotices == nil)
        #expect(state.components.datasets[dataset.id]?.name == "Retained")
        #expect(state.components.activationChoices?.contains { $0.installation.uuidString == f.second } != true)
        #expect(state.bindings?.first { $0.area == area }?.enabled == false)
        #expect(state.bindings?.first { $0.area == f.other.id }?.enabled == false)
        #expect(throws: (any Error).self) { try state.requireMember(f.key, in: area) }
    }

    @Test func excludedGrantIsClosedWithoutChangingOtherMembers() throws {
        let f = Fixture()
        var state = try f.original()
        state.components.areaMembers = [f.area.id: [f.second], f.other.id: [f.key]]
        let old = try #require(state.bindings)
        let excluded = try #require(old.first { $0.area == f.area.id && $0.component == f.key })
        try state.migratePausedComponents(registry: f.registry)
        let closed = try #require(state.bindings?.first { $0.id == excluded.id })
        #expect(!closed.enabled && closed.version == excluded.version + 1)
        #expect(closed.projects == excluded.projects && closed.generation == excluded.generation)
        #expect(state.componentEpoch(closed) != f.oldArea)
        #expect(state.components.pauseMigrationNotices == nil)
        for sibling in old where sibling.id != excluded.id {
            let active = try state.activeBinding(sibling.id)
            #expect(active.version == sibling.version && active.generation == sibling.generation)
        }
        let request = CJ.object(["action": .string("join"), "area": .id(f.area.id),
            "installation": .string(f.key), "workspaceID": .id(try #require(state.workspaceID)),
            "generation": .id(try #require(state.installed?[f.key]?.generation))])
        try state.editAreaComponents(request, registry: f.registry)
        try state.requireMember(f.key, in: f.area.id)
        #expect(throws: (any Error).self) { try state.activeBinding(excluded.id) }
        #expect(state.bindings?.first { $0.id == excluded.id }?.version == closed.version)
    }

    #if DEBUG
    @Test(arguments: [false, true], [false, true])
    func joiningCannotReviveAnExcludedRule(legacy: Bool, activate: Bool) async throws {
        let f = try await AutomationAuthorizationTests.Fixture()
        defer { f.dispose() }
        let registry = ComponentRegistry(workspace: f.service.host.directory, testImports: true)
        var state = await f.service.store.snapshot()
        let grant = f.binding
        let package = try #require(state.installed?[grant.component])
        try state.editAutomation(.object(f.request), device: f.creator.id)
        let id = try #require(state.components.rules.keys.first)
        _ = try state.enqueueAutomation(.object(["action": .string("runRule"), "rule": .id(id),
            "requestID": .id(UUID())]), device: f.host.id, now: .now)
        let sent = UUID()
        state.components.receipts[sent] = .object(["status": .string("dispatching"), "binding": .id(grant.id)])
        state.components.areaMembers = [:]
        #expect(throws: (any Error).self) { try state.activeBinding(grant.id) }
        var revoked = Set<UUID>()
        if legacy {
            state.components.pauseMigrationVersion = nil
            try state.migratePausedComponents(registry: registry) { revoked.formUnion($0) }
            #expect(state.components.rules[id]?["enabled"] == .bool(false))
            #expect(state.components.areaMembers == [:])
        }
        var fields: [String:CJ] = ["area": .id(grant.area), "workspaceID": .id(f.workspace),
            "installation": .string(grant.component), "generation": .id(try #require(package.generation))]
        if activate {
            fields["activationVersion"] = .int(1)
            fields["version"] = .string(package.manifest.version)
            fields["revision"] = .int(try #require(state.contextRevision))
            fields["hostCapabilities"] = HostCapability.advertisement
            fields["presentationVersions"] = .array(NativePresentation.supported.map(CJ.int))
            fields["intent"] = .object([:])
            let preview = try state.activationPreview(.object(fields), registry: registry, device: f.manager.id)
            #expect(preview["entries"]?.list.first?["reason"] == .string("notMember"))
            fields["requestID"] = .id(UUID())
            fields["digest"] = preview["digest"]
            fields["action"] = .string("activate")
            let tx = try ActivationTransaction(.object(fields), device: f.manager.id, in: state)
            let reviewed = try tx.review(in: state, registry: registry)
            let receipt = try state.commitActivation(tx, preview: reviewed, registry: registry, proof: nil) {
                revoked.formUnion($0)
            }
            #expect(receipt["bindings"]?.list.isEmpty == true)
            #expect(receipt["pending"]?.list.first?["reason"] == .string("notMember"))
        } else {
            fields["action"] = .string("join")
            revoked.formUnion(try state.editAreaComponents(.object(fields), registry: registry))
        }
        try state.requireMember(grant.component, in: grant.area)
        #expect(revoked == [sent])
        #expect(state.components.receipts[sent]?["status"] == .string("unknown"))
        #expect(state.components.pauseMigrationNotices == nil)
        let closed = try #require(state.bindings?.first { $0.id == grant.id })
        #expect(!closed.enabled && closed.version == grant.version + 1)
        #expect(state.components.settings[grant.id]?["operations"] == .array([]))
        #expect(throws: (any Error).self) { try state.activeBinding(grant.id) }
        let rule = try state.automation(#require(state.components.rules[id]))
        #expect(!rule.enabled && rule.pending.isEmpty && rule.version == 2)
        #expect(rule.events.count == 1 && rule.spent == 0)
        try state.saveBinding(.object(["id": .id(grant.id), "installation": .string(grant.component),
            "kind": .string("connector"), "entry": .string(grant.entry), "area": .id(grant.area),
            "version": .int(closed.version), "dataset": .id(f.dataset), "operations": .array([.string("list")])]),
            registry: registry, device: f.host.id)
        #expect(try state.activeBinding(grant.id).enabled)
        #expect(try state.claimAutomation(id, now: .now) == nil)
        #expect(state.components.rules[id]?["enabled"] == .bool(false))
    }
    #endif

    @Test func departureWithoutBindingRetiresChoicesAndNeverReusesAnEpoch() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var f = try LookupFixture(root)
        let area = try #require(f.pin.scope.areaID)
        let package = try #require(f.state.installed?.values.first)
        let key = package.storageKey
        f.state.bindings = []
        f.state.components.areaMembers = [area: [key]]
        f.state.components.memberPauses = [area: [key: .init(paused: true, epoch: UUID())]]
        try f.state.migratePausedComponents(registry: f.registry)
        let initial = try #require(f.state.componentEpoch(key, in: area))
        #expect(f.state.components.pauseMigrationNotices?[area]?[key] != nil)
        #expect(f.state.components.activationChoices?.isEmpty == false)
        #expect(f.state.components.activationChoices?.allSatisfy { !$0.enabled } == true)
        let workspace = try #require(f.state.workspaceID)
        let generation = try #require(package.generation)
        let registry = f.registry
        for action in ["leave", "join"] {
            try f.state.editAreaComponents(.object([
                "action": .string(action), "workspaceID": .id(workspace), "area": .id(area),
                "installation": .string(key), "generation": .id(generation)
            ]), registry: registry)
            #expect(f.state.components.pauseMigrationNotices?[area]?[key] == nil)
            #expect(f.state.components.memberPauses == nil)
        }
        let next = try #require(f.state.componentEpoch(key, in: area))
        #expect(next != initial)
        #expect(f.state.componentMembership[area] == [key])
        #expect(f.state.bindings?.isEmpty == true)
        f.state.uninstallComponent(key)
        #expect(f.state.components.memberEpochs?[area]?[key] == nil)
    }

    @Test func failedMigrationKeepsOldProtectionUntilRetry() throws {
        let f = Fixture()
        var state = try f.original()
        let area = f.area.id
        state.components.pausedAreas = [area]
        state.bindings?[0].version = Int.max
        let original = try #require(state.bindings?.first)
        let dispatch = UUID()
        state.components.receipts[dispatch] = .object([
            "status": .string("dispatching"), "binding": .id(original.id), "payload": .string("private")
        ])
        var revoked = Set<UUID>()
        #expect(throws: (any Error).self) {
            try state.migratePausedComponents(registry: f.registry) { revoked = $0 }
        }
        #expect(!state.componentsEnabled(area))
        #expect(state.components.pauseMigrationVersion == nil && state.components.areaMembers == nil)
        #expect(state.components.areaEpochs?[area] == f.oldArea)
        #expect(state.components.activationChoices == nil && state.components.memberEpochs == nil)
        #expect(state.bindings?.allSatisfy(\.enabled) == true && revoked.isEmpty)
        #expect(state.components.receipts[dispatch]?["status"] == .string("dispatching"))
        state.bindings?[0].version = 2
        try state.migratePausedComponents(registry: f.registry) { revoked = $0 }
        #expect(revoked == [dispatch])
        #expect(state.components.receipts[dispatch]?["status"] == .string("unknown"))
        #expect(state.components.receipts[dispatch]?["payload"] == nil)
        #expect(state.componentsEnabled(area))
        #expect(throws: (any Error).self) { try state.activeBinding(original.id) }
    }
}
