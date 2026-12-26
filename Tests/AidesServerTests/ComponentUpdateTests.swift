import AidesCore
import Foundation
import CryptoKit
import Testing
@testable import AidesServer

actor MockReleaseSource {
    var overrides: [String:Data] = [:]
    nonisolated let key = Curve25519.Signing.PrivateKey()
    private var document: Data?
    private var nextRevision = 1
    private var onDownload: (@Sendable () async throws -> Void)?
    private var truncate = false

    func publish(_ version: String = "1.0.0", changes: [String:CJ] = [:], revision: Int? = nil,
                 withdrawn: Bool = false, duplicate: Bool = false, additional: [CJ] = [], schemaVersion: Int = 2) throws {
        let data = try archive(version)
        let fields: [String:CJ] = [
            "id": .string("writing"), "name": .string("Writing"), "version": .string(version),
            "repository": .string("Aides-Project/comp-writing"), "repositoryID": .int(123),
            "ownerID": .int(368857922), "license": .string("MIT"), "minAidesVersion": .string("0.5.0"),
            "category": .string("sample"), "description": .string("Polish a paragraph while preserving its meaning."),
            "size": .int(data.count), "filename": .string("writing-" + version + ".zip"),
            "digest": .string(LocalImport.digest(data)), "commit": .string(String(repeating:"a", count: 64)),
            "entries": .array([.object(["kind":.string("skill"), "id":.string("example")])]), "capabilities":.array([])
        ]
        let row = CJ.object(fields.merging(changes) { _,new in new })
        let formatter = ISO8601DateFormatter()
        let payload = CJ.object([
            "schemaVersion":.int(schemaVersion), "revision": .int(revision ?? nextRevision),
            "issuedAt":.string(formatter.string(from:.now)),
            "expiresAt":.string(formatter.string(from:Date.now.addingTimeInterval(86400))),
            "entries":.array(withdrawn ? [] : duplicate ? [row,row] : additional + [row])
        ])
        nextRevision += 1
        let bytes = try JSONEncoder().encode(payload)
        document = try JSONEncoder().encode(["keyId":"test", "payload":bytes.base64EncodedString(),
            "signature":key.signature(for:bytes).base64EncodedString()])
    }

    func disconnect() { document = nil }
    func interrupt(_ hook: @escaping @Sendable () async throws -> Void) { onDownload = hook }
    func truncateDownload(_ enabled: Bool = true) { truncate = enabled }

    func archive(_ version: String) throws -> Data {
        if let custom = overrides[version] { return custom }
        let file = version == "1.0.0" ? "ComponentContract/writing.zip" : "ComponentUpdates/writing-" + version + ".zip"
        return try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Fixtures/" + file))
    }
    private(set) var requests: [String] = []
    func fetch(_ url: String) async throws -> Data {
        requests.append(url)
        if url == OfficialCatalog.url {
            guard let document else { throw URLError(.notConnectedToInternet) }
            return document
        }
        if url.hasPrefix("https://registry.aides.dev/packages/writing/") {
            let version = String(url.split(separator: "/").dropLast().last ?? "")
            guard url == "https://registry.aides.dev/packages/writing/\(version)/writing-\(version).zip"
            else { throw URLError(.badURL) }
            let data = try archive(version)
            if let hook = onDownload { onDownload = nil; try await hook() }
            if truncate { return data.dropLast() }
            return data
        }
        throw URLError(.badURL)
    }
}

struct ComponentUpdateTests {
    struct Fixture {
        let remote = MockReleaseSource()
        let service: AidesService
        let gateway: OperationGateway
        let device = PairedDevice(name: "Desktop")
        let area = Area(name: "Workspace", icon: .book, sortOrder: 0)
        var distribution: ComponentDistribution {
            .init(keys: ["test": remote.key.publicKey.rawRepresentation.base64EncodedString()], fetch: { try await remote.fetch($0) })
        }

        init(center: CenterStore = .init()) async throws {
            let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            let host = try Host(environment: ["AIDES_DATA_DIR": folder.appending(path: "workspace").path,
                                              "AIDES_MODEL_CACHE_DIR": folder.appending(path: "cache").path])
            service = try await AidesService(host: host, center: center)
            gateway = OperationGateway(registry: ComponentRegistry(workspace: host.directory))
            try await service.store.update { [area,device] state in
                state.app.devices.append(device)
                state.app.areas.append(area)
            }
        }
        func dispose() { try? FileManager.default.removeItem(at: service.host.directory.deletingLastPathComponent()) }

        @discardableResult
        func perform(_ action: String, _ payload: [String:CJ] = [:]) async throws -> CJ {
            let state = await service.store.snapshot()
            var input = payload
            input["action"] = .string(action)
            input["revision"] = .int(state.contextRevision ?? 0)
            return try await gateway.manage(.object(input), device: device.id, service: service, distribution: distribution)
        }

        func selection() async throws -> [String:CJ] {
            let index = try await perform("index")
            let entry = try #require(index["entries"]?.list.first)
            let target = try #require(index["selections"]?["writing"])
            var payload = ["delivery": CJ.string("registry"), "catalogEntry": entry]
            for key in ["catalogRevision","deviceID","workspaceID"] { payload[key] = index[key] }
            payload["installation"] = target["installation"]
            payload["generation"] = target["generation"]
            return payload
        }

        func join(_ package: InstalledComponent) async throws {
            let state = await service.store.snapshot()
            try await perform("join", ["workspaceID": .id(try #require(state.workspaceID)), "area": .id(area.id),
                "installation": .string(package.storageKey), "generation": .id(try #require(package.generation))])
        }

        @discardableResult
        func seedLegacy(_ bytes: Data, origin: ComponentOrigin? = nil) async throws -> InstalledComponent {
            let registry = gateway.registry
            return try await service.store.update { state in
                let prior = Set(state.installed?.keys ?? [:].keys)
                try registry.install(ComponentArchive.unpack(bytes), state: &state)
                let id = try #require(state.installed?.keys.first { !prior.contains($0) })
                state.installed?[id]?.github = origin
                state.installed?[id]?.updatePolicy = "auto"
                return try #require(state.installed?[id])
            }
        }

        func install(_ name: String) async throws -> InstalledComponent {
            try await remote.publish()
            let receipt = try await perform("install", selection())
            let state = await service.store.snapshot()
            let package = try #require(state.installed?.values.first { $0.github?.repository == name })
            #expect(receipt["installation"]?.uuid == package.installation)
            #expect(receipt["generation"]?.uuid == package.generation)
            #expect(state.bindings?.contains { $0.component == package.storageKey } != true)
            return package
        }

        func check() async throws -> [CJ] {
            try await perform("updates")["updates"]?.list ?? []
        }
    }

    @Test func nonOfficialInstallsAreRejectedWithoutFetchingOrConsumingStagedFiles() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        let archive = try await f.remote.archive("1.0.0")
        let token = UUID()
        try ComponentArchive.unpack(archive).stage(in: f.service.host.directory, id: token)
        for input: [String:CJ] in [["repository":.string("Community/fork")], ["token":.id(token)],
                                  ["zip":.string(archive.base64EncodedString())], ["url":.string("https://example.org")]] {
            await #expect(throws: (any Error).self) { try await f.perform("install", input) }
        }
        var state = await f.service.store.snapshot()
        #expect(throws: (any Error).self) {
            try f.gateway.apply(.init(state.contextRevision ?? 0, .install(token)), device: f.device.id, state: &state)
        }
        #expect(try f.gateway.registry.staged(token).files.count > 0)
        #expect(await f.remote.requests.isEmpty)
        #expect(await f.service.store.snapshot().installed?.isEmpty != false)
    }

    @Test func retainedForkNeverPollsOrUpdatesAndCannotBeReplacedByOfficialPackage() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        let archive = try await f.remote.archive("1.0.0")
        let fork = try await f.seedLegacy(archive, origin: .init(repository: "Community/fork", ownerID: 1001,
            repositoryID: 456, version: "1.0.0", digest: LocalImport.digest(archive)))
        try await f.join(fork)
        try await f.perform("bind", ["binding": .object(["area": .id(f.area.id), "kind": .string("skill"),
            "entry": .string("example"), "installation": .string(fork.storageKey)])])
        #expect(try await f.check().isEmpty)
        await #expect(throws: (any Error).self) {
            try await f.perform("policy", ["installation": .string(fork.storageKey), "updatePolicy": .string("auto")])
        }
        await #expect(throws: (any Error).self) {
            try await f.perform("install", ["installation": .string(fork.storageKey), "repository": .string("Community/fork")])
        }
        #expect(await f.remote.requests.isEmpty)
        try await f.remote.publish()
        var selection = try await f.selection()
        selection["installation"] = .string(fork.storageKey)
        selection["generation"] = fork.generation.map(CJ.id)
        await #expect(throws: (any Error).self) { try await f.perform("install",selection) }
        let official = try await f.install("Aides-Project/comp-writing")
        let result = await f.service.store.snapshot()
        #expect(result.installed?[fork.storageKey]?.generation == fork.generation)
        #expect(result.componentMembership[f.area.id] == [fork.storageKey])
        #expect(result.bindings?.first?.component == fork.storageKey && result.bindings?.count == 1)
        #expect(official.manifest.id == fork.manifest.id && official.installation != fork.installation)
        try await f.perform("uninstall", ["installation":.string(fork.storageKey)])
        #expect(await f.service.store.snapshot().installed?.count == 1)
    }

    @Test func compatibleAutomaticReplacementPreservesActiveGrants() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        let official = try await f.install("Aides-Project/comp-writing")
        try await f.join(official)
        try await f.perform("policy", ["installation": .string(official.storageKey), "updatePolicy": .string("auto")])
        try await f.perform("bind", ["binding": .object(["area": .id(f.area.id), "kind": .string("skill"),
            "entry": .string("example"), "installation": .string(official.storageKey)])])
        let before = await f.service.store.snapshot()
        try await f.remote.publish("1.0.1")
        let notices = try await f.check()
        #expect(notices.count == 1 && notices.first?["status"] == .string("installed"))
        let after = await f.service.store.snapshot()
        #expect(after.installed?[official.storageKey]?.generation != official.generation)
        #expect(try TaskBasis.fingerprint(after.bindings) == TaskBasis.fingerprint(before.bindings))
        #expect(after.componentMembership == before.componentMembership)
    }

    @Test func catalogPinsIdentityPermissionsRevisionAndReviewedBytes() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        try await f.remote.publish()
        let request = try await f.selection()
        await #expect(throws:(any Error).self) {
            try await f.perform("install", ["repository": .string("Aides-Project/comp-writing")])
        }
        for field in ["token","zip","repository","generation","installation","deviceID","workspaceID","catalogRevision"] {
            let altered = request.merging([field: CJ.id(UUID())]) { _,new in new }
            await #expect(throws:(any Error).self) { try await f.perform("install",altered) }
        }
        for field in ["id","filename","digest","repositoryID","minAidesVersion","capabilities","entries"] {
            var fields = try #require(request["catalogEntry"]?.objectValue)
            fields[field] = .string("modified")
            let altered = request.merging(["catalogEntry":.object(fields)]) { _,new in new }
            await #expect(throws:(any Error).self) { try await f.perform("install",altered) }
        }
        try await f.remote.publish(changes:["repositoryID":.int(333)])
        await #expect(throws:(any Error).self) { try await f.perform("install", request) }
        try await f.remote.publish(duplicate: true)
        await #expect(throws:(any Error).self) { try await f.perform("install", request) }
        try await f.remote.publish(changes:["entries":.array([.object(["kind":.string("view"),"id":.string("example")])])])
        let falseReview = try await f.selection()
        await #expect(throws:(any Error).self) { try await f.perform("install", falseReview) }
        try await f.remote.publish()
        await f.remote.interrupt { try await f.remote.publish(withdrawn: true) }
        await #expect(throws:(any Error).self) { try await f.perform("install",request) }
        #expect(await f.service.store.snapshot().installed?.isEmpty != false)

        try await f.remote.publish()
        await f.remote.interrupt { try await f.remote.publish() }
        try await f.perform("install",request)
        let state = await f.service.store.snapshot()
        #expect(state.installed?.values.first?.github?.repositoryID == 123)
        #expect(state.installed?.values.first?.digest == request["catalogEntry"]?["digest"]?.text)
        #expect(await f.remote.requests.allSatisfy { $0.hasPrefix("https://registry.aides.dev/") })
    }

    @Test func cachedCatalogIsReadOnlyAndRollbackIsRejectedAcrossRestart() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        try LocalImport.makeDirectory(f.gateway.registry.data)
        try Data(#"{"schemaVersion":1,"entries":[]}"#.utf8)
            .write(to: f.gateway.registry.data.appending(path:"official-index-v1.json"))
        await #expect(throws:(any Error).self) { try await f.perform("index") }
        try await f.remote.publish(revision: 4)
        let request = try await f.selection()
        let reopened = try await AidesService(host: f.service.host)
        try await f.remote.publish(revision: 3)
        let cached = try await f.gateway.manage(.object(["action": .string("index")]), device: f.device.id,
            service: reopened, distribution: f.distribution)
        #expect(cached["cached"] == .bool(true))
        #expect(cached["catalogRevision"] == .int(4))
        await #expect(throws:(any Error).self) { try await f.perform("install",request) }
        try await f.remote.publish(revision: 4, withdrawn: true)
        #expect(try await f.perform("index")["cached"] == .bool(true))
        await f.remote.disconnect()
        #expect(try await f.perform("index")["cached"] == .bool(true))
        await #expect(throws:(any Error).self) { try await f.perform("install",request) }
        #expect(await f.service.store.snapshot().installed?.isEmpty != false)
    }

    @Test func officialRepairAndVersionOnlyUpdateKeepIdentityAndNeverAdoptLocalImports() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        let original = try await f.install("Aides-Project/comp-writing")
        let zip = try await f.remote.archive("1.0.0")
        try await f.seedLegacy(zip)
        let local = try #require(await f.service.store.snapshot().installed?.values.first { $0.github == nil })
        try await f.perform("install", f.selection())
        let intact = await f.service.store.snapshot()
        #expect(intact.installed?[original.storageKey]?.generation == original.generation)
        let old = f.gateway.registry.root.appending(path: original.directoryName).appending(path: "component.json")
        try Data("damaged".utf8).write(to: old)
        #expect(try await f.perform("index")["selections"]?["writing"]?["status"] == .string("repair"))
        let request = try await f.selection()
        try await f.perform("install", request)
        let repaired = try #require(await f.service.store.snapshot().installed?[original.storageKey])
        #expect(repaired.generation != original.generation)
        #expect(repaired.digest == original.digest)
        await #expect(throws:(any Error).self) { try await f.perform("install", request) }
        try await f.perform("policy", ["installation": .string(original.storageKey), "updatePolicy": .string("auto")])
        try await f.remote.publish("1.0.1")
        #expect(try await f.check().first?["status"] == .string("installed"))
        let upgraded = await f.service.store.snapshot()
        #expect(upgraded.installed?[original.storageKey]?.manifest.version == "1.0.1")
        #expect(upgraded.installed?[local.storageKey]?.generation == local.generation)
        try await f.remote.publish("1.0.2")
        let review = try await f.perform("updates", ["fresh":.bool(true)])
        #expect(review["updates"]?.list.first?["status"] == .string("review"))
        #expect(await f.service.store.snapshot().installed?[original.storageKey]?.manifest.version == "1.0.1")
        #expect(await f.remote.requests.allSatisfy { $0.hasPrefix("https://registry.aides.dev/") })
    }

    @Test func rejectionWhenRevokedOrInterruptedDuringDownload() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        try await f.remote.publish()
        let request = try await f.selection()
        await f.remote.interrupt { try await f.service.store.update { $0.app.devices.removeAll() } }
        await #expect(throws:(any Error).self) { try await f.perform("install", request) }
        await #expect(throws:(any Error).self) { try await f.perform("index") }
        try await f.service.store.update { $0.app.devices.append(f.device) }
        await f.remote.truncateDownload()
        await #expect(throws:(any Error).self) { try await f.perform("install", request) }
        #expect(await f.service.store.snapshot().installed?.isEmpty != false)
    }

    @Test func concurrentConfirmationCommitsOnlyOnce() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        try await f.remote.publish()
        let request = try await f.selection()
        async let first = try? f.perform("install",request)
        async let second = try? f.perform("install",request)
        let results = await [first, second]
        #expect(results.compactMap { $0 }.count == 1)
        #expect(await f.service.store.snapshot().installed?.count == 1)
    }

    @Test func legacyGitHubOriginRetainsItsBindingAndRejectsRecreatedRepository() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        // An existing installation has exactly the old GitHub metadata and no catalog watermark.
        let bytes = try await f.remote.archive("1.0.0")
        let seed = try await f.seedLegacy(bytes)
        try await f.join(seed)
        let identity = try #require(await f.service.store.snapshot().installed?.keys.first)
        let digest = LocalImport.digest(bytes)
        try await f.service.store.update { state in
            state.installed?[identity]?.github = ComponentOrigin(repository:"Aides-Project/comp-writing",
                ownerID:368857922, repositoryID:123, version:"1.0.0", digest:digest)
            state.installed?[identity]?.digest = digest
        }
        try await f.perform("bind", ["binding":.object(["area":.id(f.area.id), "kind":.string("skill"),
            "entry":.string("example"), "installation":.string(identity)])])
        let previous = await f.service.store.snapshot()
        let grant = try #require(previous.bindings?.first)
        try await f.remote.publish()
        #expect(try await f.check().isEmpty)
        #expect(await f.remote.requests == [OfficialCatalog.url])
        let intact = await f.service.store.snapshot()
        #expect(intact.installed?[identity]?.generation == previous.installed?[identity]?.generation)
        #expect(intact.bindings?.first?.id == grant.id && intact.bindings?.first?.enabled == true)
        #expect(intact.bindings?.first?.version == grant.version && intact.contextRevision == previous.contextRevision)
        for changes: [String:CJ] in [["repositoryID":.int(333)], ["digest":.string(String(repeating:"0",count:64))]] {
            try await f.remote.publish(changes:changes)
            #expect(try await f.perform("index")["selections"]?["writing"]?["status"] == .string("blocked"))
            let request = try await f.selection()
            await #expect(throws:(any Error).self) { try await f.perform("install", request) }
        }
        try await f.remote.publish("1.0.1")
        let upgrade = try await f.selection()
        try await f.perform("install", upgrade)
        let final = await f.service.store.snapshot()
        #expect(final.installed?[identity]?.generation != previous.installed?[identity]?.generation)
        // An explicitly confirmed version-only update passes the same
        // compatibility and identity checks as its background equivalent.
        #expect(final.bindings?.first?.enabled == true && final.bindings?.first?.version == grant.version)
        #expect(final.bindings?.first?.generation == grant.generation)
        #expect(final.installed?[identity]?.executionGeneration == previous.installed?[identity]?.generation)
        #expect(await f.remote.requests.allSatisfy { $0.hasPrefix("https://registry.aides.dev/") })
    }

    @Test func hostCompatibilityUsesServerBuild() throws {
        #expect(try PackageContract.supports(AidesVersion.current))
        #expect(try PackageContract.supports("0.5.0", host: "0.6.0"))
        #expect(try !PackageContract.supports("0.6.1", host: "0.6.0"))
    }

    /// Set AIDES_VERIFY_REGISTRY to "production" for a public readback or to
    /// an isolated published mirror (test-keyring.json, v2/index.json, packages/).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_VERIFY_REGISTRY"] != nil))
    func verifyRegisteredOfficialPackages() async throws {
        let location = try #require(ProcessInfo.processInfo.environment["AIDES_VERIFY_REGISTRY"])
        let f = try await Fixture()
        defer { f.dispose() }
        let source: ComponentDistribution
        if location == "production" {
            source = ComponentDistribution()
        } else {
            let folder = URL(fileURLWithPath: location)
            let keys = try JSONDecoder().decode([String:String].self, from: Data(contentsOf: folder.appending(path: "test-keyring.json")))
            source = ComponentDistribution(keys: keys) { path in
                let root = "https://registry.aides.dev/"
                guard path.hasPrefix(root), !path.contains("..") else { throw URLError(.badURL) }
                return try Data(contentsOf: folder.appending(path: String(path.dropFirst(root.count))))
            }
        }
        let query = CJ.object(["action":.string("index"), "hostCapabilities":HostCapability.advertisement])
        let initial = try await f.gateway.manage(query, device: f.device.id, service: f.service, distribution: source)
        let entries = try #require(initial["entries"]?.list)
        try #require(!entries.isEmpty)
        // The signed index alone cannot detect omissions. Compare with an
        // independent build lock when exercising a release or local batch.
        if let path = ProcessInfo.processInfo.environment["AIDES_REGISTRY_LOCK"] {
            let lock = try JSONDecoder().decode(CJ.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
            let packages = try #require(lock["packages"]?.objectValue)
            let artifacts = try #require(lock["artifacts"]?.objectValue)
            let ids = Set(try entries.map { try $0.field("id") })
            try #require(ids == Set(packages.keys) && ids == Set(artifacts.keys))
            for entry in entries {
                let id = try entry.field("id")
                #expect(entry["commit"] == packages[id], "Different source for \(id)")
                #expect(entry["version"] == artifacts[id]?["version"], "Different version for \(id)")
                #expect(entry["digest"] == artifacts[id]?["digest"], "Different archive for \(id)")
            }
        }
        let legacy = try await f.gateway.manage(.object(["action":.string("index")]), device: f.device.id,
                                                service: f.service, distribution: source)
        for item in entries {
            let id = try #require(item["id"]?.text)
            let needsHost = item["capabilities"]?.list.contains { $0["adapter"] == .string("host") } == true
            let expected = needsHost ? "incompatible" : "installable"
            #expect(legacy["selections"]?[id]?["status"] == .string(expected), "Legacy client: \(id)")
            let index = try await f.gateway.manage(query, device: f.device.id, service: f.service, distribution: source)
            #expect(index["cached"] == .bool(false))
            let entry = try #require(index["entries"]?.list.first { $0["id"] == .string(id) })
            #expect(index["selections"]?[id]?["status"] == .string("installable"))
            var request: [String:CJ] = ["action":.string("install"), "delivery":.string("registry"), "catalogEntry":entry,
                                        "hostCapabilities":HostCapability.advertisement]
            for field in ["workspaceID","deviceID","revision","catalogRevision","registryVersion"] { request[field] = index[field] }
            _ = try await f.gateway.manage(.object(request), device: f.device.id, service: f.service, distribution: source)
            let state = await f.service.store.snapshot()
            let record = try #require(state.installed?.values.first { $0.manifest.id == id })
            #expect(record.github?.official == true && record.digest == entry["digest"]?.text)
            #expect(state.bindings?.isEmpty != false && state.components.connections.isEmpty)
            try f.gateway.registry.verifyContents(record)
            print("Validated", id, record.manifest.version, entry["digest"]?.text ?? "")
        }
        let state = await f.service.store.snapshot()
        #expect(state.installed?.count == entries.count)
    }
}

extension ComponentUpdateTests {
    /// Test fixtures use the same ephemeral key for a series of increasing revisions.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_STAGED_CATALOGS"] != nil))
    func stagedOfficialLifecycle() async throws {
        let folder = URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["AIDES_STAGED_CATALOGS"]))
        let keys = try JSONDecoder().decode([String:String].self,from:Data(contentsOf:folder.appending(path:"test-keyring.json")))
        let f = try await Fixture()
        defer { f.dispose() }
        var prior = [String:String]()
        for stage in ["published","prior","index","patch"] {
            let distribution = ComponentDistribution(keys:keys) { url in
                let prefix = "https://registry.aides.dev/"
                guard url.hasPrefix(prefix), !url.contains("..") else { throw URLError(.badURL) }
                let relative = String(url.dropFirst(prefix.count))
                return try Data(contentsOf:folder.appending(path:relative == "v2/index.json" ? "v2/"+stage+".json" : relative))
            }
            func manage(_ payload:[String:CJ]) async throws -> CJ {
                try await f.gateway.manage(.object(payload),device:f.device.id,service:f.service,distribution:distribution)
            }
            func index() async throws -> CJ { try await manage(["action":.string("index"),"hostCapabilities":HostCapability.advertisement]) }
            let current = try await index()
            try #require(current["cached"] == .bool(false))
            let entries = try #require(current["entries"]?.list)
            try #require(!entries.isEmpty)
            if stage == "patch" {
                let ids = Set(try entries.map { try $0.field("id") })
                try #require(ids == Set(prior.keys))
            }
            for entry in entries {
                let id = try entry.field("id")
                func install(_ expected:String) async throws -> InstalledComponent {
                    let catalog = try await index()
                    let target = try #require(catalog["selections"]?[id])
                    try #require(target["status"]?.text == expected)
                    var payload:[String:CJ] = ["action":.string("install"),"delivery":.string("registry"),"catalogEntry":entry,
                                                "hostCapabilities":HostCapability.advertisement]
                    for key in ["catalogRevision","deviceID","workspaceID","revision","registryVersion"] { payload[key] = catalog[key] }
                    for key in ["installation","generation"] { payload[key] = target[key] }
                    let result = try await manage(payload)
                    let key = try result.field("installation")
                    let installed = try #require(await f.service.store.snapshot().installed?[key])
                    #expect(installed.github?.official == true && installed.digest == entry["digest"]?.text)
                    try f.gateway.registry.verifyContents(installed)
                    return installed
                }
                let item = try await install(prior[id] == nil ? "installable" : "available")
                if let key = prior[id] { #expect(item.storageKey == key && item.updatePolicy == "manual") }
                else {
                    try await f.join(item)
                    try await f.perform("policy",["installation":.string(item.storageKey),"updatePolicy":.string("manual")])
                }
                prior[id] = item.storageKey
                if stage == "index" {
                    let root = f.gateway.registry.root.appending(path:item.directoryName)
                    try Data("damaged".utf8).write(to:root.appending(path:"component.json"))
                    let repaired = try await install("repair")
                    #expect(repaired.generation != item.generation && repaired.storageKey == item.storageKey)
                }
                print("Verified",stage,id,item.manifest.version)
            }
            let state = await f.service.store.snapshot()
            #expect(state.installed?.count == entries.count)
            #expect(Set(state.componentMembership[f.area.id] ?? []) == Set(prior.values))
            #expect(state.bindings?.isEmpty != false && state.components.connections.isEmpty)
        }
        for key in prior.values { try await f.perform("uninstall",["installation":.string(key)]) }
        #expect(await f.service.store.snapshot().installed?.isEmpty != false)
    }
}

extension ComponentUpdateTests {
    @Test func v1CacheAndWatermarkAreNeitherReadNorOverwritten() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        try await f.remote.publish(revision: 999, schemaVersion: 1)
        let bytes = try await f.remote.fetch(OfficialCatalog.url)
        let legacy = try OfficialCatalog(bytes, keys: f.distribution.keys, expected: .v1)
        let stamp = Data(#"{"revision":999,"digest":"\#(legacy.stamp.digest)"}"#.utf8)
        #expect(try JSONDecoder().decode(OfficialCatalog.Stamp.self, from: stamp) == legacy.stamp)
        try await f.service.store.auxiliary { _, tx in
            try tx.write("CREATE TABLE signed_catalog_v1 (id INTEGER PRIMARY KEY, stamp BLOB, envelope BLOB)")
            try tx.write("INSERT INTO signed_catalog_v1 VALUES(1, ?, ?)", [.blob(stamp), .blob(bytes)])
            #expect(throws: (any Error).self) { try legacy.accept(bytes, in: tx) }
        }
        await #expect(throws: (any Error).self) { try await f.perform("index") }
        await f.remote.disconnect()
        await #expect(throws: (any Error).self) { try await f.perform("index") }
        try await f.remote.publish(revision: 1)
        let current = try await f.perform("index")
        #expect(current["cached"] == .bool(false) && current["catalogRevision"] == .int(1))
        try await f.remote.publish(revision: 1000, schemaVersion: 1)
        let cached = try await f.perform("index")
        #expect(cached["cached"] == .bool(true) && cached["catalogRevision"] == .int(1))
        #expect(await f.remote.requests.allSatisfy { $0 == "https://registry.aides.dev/v2/index.json" })
        try await f.service.store.auxiliary { _, tx in
            #expect(try tx.rows("SELECT stamp FROM signed_catalog_v1") == [stamp])
            #expect(try tx.rows("SELECT envelope FROM signed_catalog_v1") == [bytes])
            #expect(try OfficialCatalog.accepted(tx)?.schemaVersion == .v2)
            // Even a misplaced legacy stamp with a smaller revision must fail closed.
            try tx.write("UPDATE signed_catalog_v2 SET stamp = ?", [.blob(stamp)])
        }
        try await f.remote.publish(revision: 1001)
        await #expect(throws: (any Error).self) { try await f.perform("index") }
    }

    @Test func crossChannelResponseAfterDownloadNeverCommits() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        try await f.remote.publish()
        let choice = try await f.selection()
        await f.remote.interrupt { try await f.remote.publish(schemaVersion: 1) }
        await #expect(throws: (any Error).self) { try await f.perform("install", choice) }
        #expect(await f.service.store.snapshot().installed?.isEmpty != false)
        let item = try await f.install("Aides-Project/comp-writing")
        try await f.remote.publish("1.0.1")
        await f.remote.interrupt { try await f.remote.publish("1.0.1", schemaVersion: 1) }
        let result = try await f.perform("updates", ["fresh": .bool(true)])
        #expect(result["updates"]?.list.first?["status"] == .string("unavailable"))
        #expect(await f.service.store.snapshot().installed?[item.storageKey]?.generation == item.generation)
        try f.gateway.registry.verifyContents(item)
    }
}

private extension MockReleaseSource {
    // Use the exact ZIP represented by the shared v2 vector, re-signed by
    // this disposable test server at the current time for the live gateway.
    func publishHostUpgrade() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Fixtures/Registry")
        let vectors = try JSONDecoder().decode(CJ.self, from: Data(contentsOf: root.appending(path: "channels.json")))
        let keys = try #require(vectors["keys"]?.objectValue).compactMapValues(\.stringValue)
        let entries = try vectors["cases"]?.list.compactMap { example -> CJ? in
            guard example["valid"] == .bool(true), example["schemaVersion"] == .int(2) else { return nil }
            let catalog = try OfficialCatalog(Data(example.field("document").utf8), keys: keys)
            return catalog.entries.first { $0["capabilities"]?.list.first?["adapter"] == .string("host") }
        }
        let row = try #require(entries?.first)
        let bytes = try Data(contentsOf: root.appending(path: row.field("filename")))
        #expect(row["digest"] == .string(LocalImport.digest(bytes)))
        let version = try row.field("version")
        overrides[version] = bytes
        try publish(version, changes: try #require(row.objectValue))
    }
}

extension ComponentUpdateTests {
    @Test func oldClientsCanInstallLegacyEntriesButCannotConfirmHostUpgrades() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        let initial = try await f.install("Aides-Project/comp-writing")
        try await f.remote.publishHostUpgrade()
        let legacy = try await f.perform("index")
        #expect(legacy["schemaVersion"] == .int(1) && legacy["registryVersion"] == .int(2))
        #expect(legacy["selections"]?["writing"]?["status"] == .string("incompatible"))
        let index = try await f.perform("index", ["hostCapabilities": HostCapability.advertisement])
        #expect(index["selections"]?["writing"]?["status"] == .string("available"))
        let selection = try await f.selection()
        let count = await f.remote.requests.count
        await #expect(throws: (any Error).self) { try await f.perform("install", selection) }
        #expect(await f.remote.requests.count == count + 1) // signed index only
        var choice = selection
        choice["registryVersion"] = .int(2)
        choice["hostCapabilities"] = .object(["file": .int(2), "format": .int(1)])
        await #expect(throws: (any Error).self) { try await f.perform("install", choice) }
        #expect(await f.remote.requests.last?.hasSuffix(".zip") == true)
        choice["hostCapabilities"] = .object(["file": .int(1)])
        choice["registryVersion"] = .int(1)
        await #expect(throws: (any Error).self) { try await f.perform("install", choice) }
        #expect(await f.service.store.snapshot().installed?[initial.storageKey]?.generation == initial.generation)
        choice["registryVersion"] = .int(2)
        try await f.perform("install", choice)
        let updated = try #require(await f.service.store.snapshot().installed?[initial.storageKey])
        #expect(updated.manifest.version == "1.0.1" && updated.hostRequirements == .object(["file": .int(1)]))
        #expect(await f.service.store.snapshot().bindings?.isEmpty != false)
    }
}
