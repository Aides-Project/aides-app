import AidesCore
import CryptoKit
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct ComponentRetirementTests {
    private let terminalID = 1499018457

    // Frozen release metadata from the v1 and v2 signed catalogs. Test files
    // below are independent synthetic contents, never a published archive.
    private func releasedDigest(_ version: String) -> String {
        version == "1.0.0" ? "22538e4d670a7fdf254c3a87b95fce2c81674931652a18a8b39593e27bac49b3" :
            "8954896a554eae2a516d9d0f627fbb56dfa0e7b89b815f7af8c4b7372bef8f7f"
    }

    private func entry(version: String) -> CJ {
        .object([
            "id": .string("terminal"), "name": .string("Terminal"), "version": .string(version),
            "ownerID": .int(368857922), "repositoryID": .int(terminalID),
            "repository": .string("Aides-Project/comp-terminal"), "category": .string("developer"),
            "minAidesVersion": .string("0.8.0"), "description": .string("Fixed commands"),
            "size": .int(10), "filename": .string("terminal-" + version + ".zip"), "digest": .string(releasedDigest(version)),
            "commit": .string(String(repeating: "c", count: 40)),
            "entries": .array([.object(["kind": .string("connector"), "id": .string("folder")])]),
            "capabilities": .array([])
        ])
    }

    @Test func withdrawnRowsAreStillVerifiedAndStampedInBothRegistryVersions() async throws {
        let source = MockReleaseSource()
        let keys = ["test": source.key.publicKey.rawRepresentation.base64EncodedString()]
        for channel in [OfficialCatalog.Channel.v1, .v2] {
            let row = entry(version: channel == .v1 ? "1.0.0" : "1.3.0")
            try await source.publish(additional: [row], schemaVersion: channel.rawValue)
            let document = try await source.fetch(OfficialCatalog.url)
            let bytes = try OfficialCatalog.verifiedPayload(document, keys: keys)
            let catalog = try OfficialCatalog(document, keys: keys, expected: channel)
            #expect(catalog.stamp.digest == LocalImport.digest(bytes))
            #expect(catalog.entries.compactMap { $0["id"]?.text } == ["writing"])

            var malformed = try #require(row.objectValue)
            malformed["digest"] = .string("invalid")
            try await source.publish(additional: [.object(malformed)], schemaVersion: channel.rawValue)
            let invalid = try await source.fetch(OfficialCatalog.url)
            #expect(throws: (any Error).self) { try OfficialCatalog(invalid, keys: keys, expected: channel) }
        }
    }

    @Test func oldSelectionCannotStartADownload() async throws {
        let fixture = try await ComponentUpdateTests.Fixture()
        defer { fixture.dispose() }
        let row = entry(version: "1.3.0")
        try await fixture.remote.publish(additional: [row])
        let index = try await fixture.perform("index")
        #expect(index["selections"]?["terminal"] == nil)
        var request: [String: CJ] = ["delivery": .string("registry"), "catalogEntry": row]
        for key in ["workspaceID", "deviceID", "catalogRevision", "registryVersion"] {
            request[key] = index[key]
        }
        await #expect(throws: (any Error).self) { try await fixture.perform("install", request) }
        let requests = await fixture.remote.requests
        #expect(!requests.contains { $0.contains("/packages/terminal/") })
        let state = await fixture.service.store.snapshot()
        #expect(state.installed?.isEmpty != false)
    }

    @Test(arguments: ["1.0.0", "1.3.0"])
    func storedOfficialOriginSkipsUpdatesButRetainsTheGrantOnRestart(_ version: String) async throws {
        let f = try await ComponentUpdateTests.Fixture()
        defer { f.dispose() }
        let registry = f.gateway.registry, area = f.area.id
        let origin = ComponentOrigin(repository: "Aides-Project/comp-terminal", ownerID: 368857922,
                                     repositoryID: terminalID, version: version, digest: releasedDigest(version))
        let manifest = #"""
        {"schemaVersion":1,"id":"terminal","name":"Terminal","version":"\#(version)","minAidesVersion":"0.5.0",
         "connectors":[{"id":"folder","name":"Folder","entry":"connector/folder.json"}]}
        """#
        let connector = #"""
        {"operations":[{"id":"location","name":"Location","effects":["read","execute"],"availability":["view"],
        "input":{"type":"object"},"output":{"type":"object"},"execution":{"adapter":"cli","program":"/bin/pwd","arguments":["-P"]}}]}
        """#
        let record = try await f.service.store.update { state in
            // Seed the old state directly in the disposable database. The current
            // installation path must never accept a fresh grant from this origin.
            let files = ["component.json": Data(manifest.utf8), "connector/folder.json": Data(connector.utf8)]
            try registry.install(LocalImport(source: "test", files: files), state: &state)
            let local = try #require(state.installed?.values.first)
            let key = local.storageKey
            state.components.areaMembers = [area: [key]]
            let grant = ComponentBinding(area: area, component: key, kind: .connector, entry: "folder")
            try state.bind(grant)
            state.components.settings[grant.id] = .object(["operations": .array([.string("location")])])
            let frozen = InstalledComponent(manifest: local.manifest, source: origin.digest, hashes: local.hashes,
                generation: local.generation, installation: local.installation, github: origin,
                digest: origin.digest, definitions: local.definitions, updatePolicy: "auto")
            state.installed?[key] = frozen
            return frozen
        }
        let before = await f.service.store.snapshot()
        let grant = try #require(before.bindings?.first)
        for action in ["revision", "catalog"] {
            let caps = try await f.perform(action)
            #expect(caps["componentRetirementVersion"] == .int(1))
        }
        await #expect(throws: (any Error).self) {
            try await f.perform("policy", ["installation": .string(record.storageKey), "updatePolicy": .string("manual")])
        }
        // An old host committed this receipt before losing its response.
        // Seed only a completed activation, not a new operation or authority.
        let installation = try #require(record.installation)
        let generation = try #require(record.generation)
        let workspace = try #require(before.workspaceID)
        let requestID = UUID()
        let request: [String: CJ] = [
            "action": .string("activate"), "activationVersion": .int(1),
            "revision": .int(before.contextRevision ?? 0), "workspaceID": .id(workspace),
            "area": .id(area), "installation": .id(installation), "generation": .id(generation),
            "version": .string(version), "requestID": .id(requestID), "digest": .string("old-review"),
            "hostCapabilities": HostCapability.advertisement, "intent": .object([:]),
            "presentationVersions": .array(NativePresentation.supported.map(CJ.int))
        ]
        let result: CJ = .object(["requestID": .id(requestID), "installation": .id(installation),
            "area": .id(area), "generation": .id(generation), "revision": .int(before.contextRevision ?? 0),
            "bindings": .array([.object(["id": .id(grant.id), "version": .int(grant.version)])])])
        let accepted = try ActivationTransaction(.object(request), device: f.device.id, in: before)
        try await f.service.store.update { state in accepted.persist(result, in: &state) }
        let reopened = try await AidesService(host: f.service.host)
        func manage(_ payload: [String: CJ]) async throws -> CJ {
            try await f.gateway.manage(.object(payload), device: f.device.id, service: reopened,
                                       distribution: f.distribution)
        }
        var receipt = request
        receipt["action"] = .string("activationReceipt")
        receipt["intent"] = nil
        #expect(try await manage(receipt) == result)
        #expect(try await manage(request) == result)
        var pending = request
        pending["requestID"] = .id(UUID())
        // Simulate an earlier confirmation which never committed. It must
        // pass the live review before any new binding or proof acquisition.
        do {
            _ = try await manage(pending)
            Issue.record("A pending activation acquired a new grant")
        } catch let error as Abort {
            #expect(error.status == .forbidden || error.status == .conflict)
        }
        let recovered = await reopened.store.snapshot()
        #expect(recovered.components.activationReceipts?.count == 1)
        #expect(recovered.contextRevision == before.contextRevision)
        #expect(recovered.bindings?.count == 1)
        for mode in [ComponentUpdateCoordinator.Trigger.cached, .explicit, .periodic, .online] {
            let updates = try await reopened.componentUpdates.scan(mode, service: reopened,
                gateway: f.gateway, distribution: f.distribution)
            #expect(updates.isEmpty)
        }
        #expect(await f.remote.requests.isEmpty)
        let current = await reopened.store.snapshot()
        let old = try #require(current.installed?[record.storageKey])
        #expect(old.github?.retired == true && old.digest == origin.digest && old.effectiveUpdatePolicy == "auto")
        #expect(old.generation == record.generation)
        try registry.verifyContents(old)
        #expect(try current.activeBinding(grant.id).generation == grant.generation)
        #expect(current.components.settings[grant.id] == before.components.settings[grant.id])
        try await reopened.store.update { state in
            let close = CJ.object(["id": .id(grant.id), "version": .int(grant.version), "entry": .string("folder"),
                "kind": .string("connector"), "installation": .id(installation), "area": .id(area),
                "enabled": .bool(false), "operations": .array([.string("location")])])
            try state.saveBinding(close, registry: registry, device: f.device.id)
        }
        for payload in [request, receipt, pending] {
            await #expect(throws: (any Error).self) { try await manage(payload) }
        }
        let closed = await reopened.store.snapshot()
        #expect(closed.bindings?.first?.enabled == false && closed.bindings?.count == 1)
        #expect(closed.components.settings[grant.id] == before.components.settings[grant.id])
        #expect(await f.remote.requests.isEmpty)
    }

    @Test func frozenInstallationKeepsExistingGrantsButCannotAddOrReactivateThem() throws {
        let digest = releasedDigest("1.3.0")
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let registry = ComponentRegistry(workspace: root)
        let manifest = try JSONDecoder().decode(ComponentManifest.self, from: Data(#"""
        {"schemaVersion":1,"id":"terminal","name":"Terminal","version":"1.3.0",
         "connectors":[{"id":"folder","name":"Folder","entry":"folder.json"}],
         "views":[{"id":"inspect","name":"Inspect","entry":"inspect.json","requires":["connector:folder"]}]}
        """#.utf8))
        let origin = ComponentOrigin(repository: "Aides-Project/comp-terminal", ownerID: 368857922,
                                     repositoryID: terminalID, version: manifest.version, digest: digest)
        let package = InstalledComponent(manifest: manifest, source: digest, hashes: [:], installation: UUID(),
            github: origin, digest: digest, definitions: ["folder.json": .object(["operations": .array([])]),
                                                        "inspect.json": .object([:])])
        let key = package.storageKey
        let area = Area(name: "First", icon: .book, sortOrder: 0)
        let other = Area(name: "Second", icon: .book, sortOrder: 1)
        let device = PairedDevice(name: "Owner")
        let workspace = UUID()
        var state = ServerState()
        state.workspaceID = workspace
        state.app.devices = [device]
        state.app.areas = [area, other]
        state.installed = [key: package]
        var legacy = ComponentBinding(area: area.id, component: key, kind: .connector, entry: "folder")
        legacy.version = 1
        legacy.generation = UUID()
        var page = ComponentBinding(area: area.id, component: key, kind: .view, entry: "inspect")
        page.version = 1
        page.generation = UUID()
        state.bindings = [legacy, page]
        state.migrateComponentMembership()
        let settings = CJ.object(["operations": .array([.string("location")])])
        state.components.settings[legacy.id] = settings
        state.components.settings[page.id] = .object(["connector": .id(legacy.id), "connectorVersion": .int(1)])
        let receipt = UUID()
        let record = CJ.object(["binding": .id(legacy.id), "version": .int(1), "status": .string("unknown"),
            "device": .id(device.id), "area": .id(area.id), "page": .id(page.id), "pageVersion": .int(1),
            "operation": .string("location"), "timestamp": .int(Int(Date.now.timeIntervalSince1970)),
            "pageGeneration": .id(try #require(page.generation)), "generation": .id(try #require(legacy.generation))])
        state.components.receipts[receipt] = record
        let generation = try #require(package.generation)
        func membership(_ action: String, _ area: Area) -> CJ {
            .object(["action": .string(action), "workspaceID": .id(workspace), "area": .id(area.id),
                     "installation": .string(key), "generation": .id(generation)])
        }
        let fresh = ComponentBinding(area: area.id, component: key, kind: .connector, entry: "folder")
        #expect(throws: (any Error).self) { try state.bind(fresh) }
        do {
            try state.editAreaComponents(membership("join", other), registry: registry)
            Issue.record("Rejoined a retired package")
        } catch let error as Abort { #expect(error.status == .forbidden) }
        #expect(try state.activeBinding(legacy.id).generation == legacy.generation)
        #expect(state.components.settings[legacy.id] == settings)
        #expect(state.components.receipts[receipt] == record)
        let warnings = try state.componentPending(area: area.id, device: device.id)
        #expect(warnings["items"]?.list.first?["binding"] == .id(page.id))
        #expect(warnings["items"]?.list.first?["status"] == .string("unknown"))
        let catalog = try state.componentCatalog(.object([:]))
        let row = try #require(catalog["installations"]?.list.first)
        #expect(row.isRetiredRepository && row["bindingCount"] == .int(2))

        // A same-named fork and a development import have separate trust identities.
        var fork = state
        fork.installed?[key]?.github = ComponentOrigin(repository: "Independent/comp-terminal", ownerID: 23,
            repositoryID: 42, version: manifest.version, digest: digest)
        try fork.bind(fresh)
        #expect(try fork.activeBinding(fresh.id).enabled)
        fork = state
        fork.installed?[key]?.github = nil
        try fork.bind(fresh)
        #expect(try fork.activeBinding(fresh.id).enabled)

        let disable = CJ.object(["id": .id(legacy.id), "version": .int(1), "entry": .string("folder"),
            "kind": .string("connector"), "installation": .string(key), "area": .id(area.id),
            "enabled": .bool(false), "operations": .array([.string("entries")])])
        try state.saveBinding(disable, registry: registry, device: device.id)
        #expect(state.components.settings[legacy.id] == settings)
        var stopped = try #require(state.bindings?.first(where: { $0.id == legacy.id }))
        #expect(!stopped.enabled)
        stopped.enabled = true
        #expect(throws: (any Error).self) { try state.bind(stopped) }
        try state.editAreaComponents(membership("leave", area), registry: registry)
        #expect(state.bindings?.isEmpty == true)
        #expect(state.componentMembership[area.id] == nil)
        #expect(state.installed?[key]?.generation == generation)
        state.uninstallComponent(key)
        #expect(state.installed?[key] == nil)
    }
}
