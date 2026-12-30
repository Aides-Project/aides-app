import AidesCore
import CryptoKit
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct ComponentRetirementTests {
    private let digest = String(repeating: "a", count: 64)
    private let terminalID = 1499018457

    private func entry(version: String) -> CJ {
        .object([
            "id": .string("terminal"), "name": .string("Terminal"), "version": .string(version),
            "ownerID": .int(368857922), "repositoryID": .int(terminalID),
            "repository": .string("Aides-Project/comp-terminal"), "category": .string("developer"),
            "minAidesVersion": .string("0.8.0"), "description": .string("Fixed commands"),
            "size": .int(10), "filename": .string("terminal-" + version + ".zip"), "digest": .string(digest),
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

    @Test func frozenInstallationKeepsExistingGrantsButCannotAddOrReactivateThem() throws {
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
        let receipts = try state.projectedReceipts(area: area.id, device: device.id)
        #expect(receipts["items"]?.list.first?["id"] == .id(receipt))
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
