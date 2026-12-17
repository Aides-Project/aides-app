import AidesCore
import Foundation
import CryptoKit
import Testing
@testable import AidesServer

private actor MockReleaseSource {
    private var version = "1.0.0"
    private var transferred = false
    nonisolated let key = Curve25519.Signing.PrivateKey()
    private var document: Data?
    private var nextRevision = 1
    private var onDownload: (@Sendable () async throws -> Void)?
    private var truncate = false

    func publish(_ version: String = "1.0.0", changes: [String:CJ] = [:], revision: Int? = nil,
                 withdrawn: Bool = false, duplicate: Bool = false) throws {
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
            "schemaVersion":.int(1), "revision": .int(revision ?? nextRevision),
            "issuedAt":.string(formatter.string(from:.now)),
            "expiresAt":.string(formatter.string(from:Date.now.addingTimeInterval(86400))),
            "entries":.array(withdrawn ? [] : duplicate ? [row,row] : [row])
        ])
        nextRevision += 1
        let bytes = try JSONEncoder().encode(payload)
        document = try JSONEncoder().encode(["keyId":"test", "payload":bytes.base64EncodedString(),
            "signature":key.signature(for:bytes).base64EncodedString()])
    }

    func disconnect() { document = nil }
    func interrupt(_ hook: @escaping @Sendable () async throws -> Void) { onDownload = hook }
    func truncateDownload() { truncate = true }

    func archive(_ version: String) throws -> Data {
        let file = version == "1.0.0" ? "ComponentContract/writing.zip" : "ComponentUpdates/writing-" + version + ".zip"
        return try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Fixtures/" + file))
    }
    private(set) var requests: [String] = []
    func configure(_ version: String, transferred: Bool = false) {
        self.version = version
        self.transferred = transferred
    }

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
        let repository = "Community/fork"
        let base = "https://api.github.com/repos/" + repository
        if url == base {
            let owner = transferred ? 1002 : 1001
            let record = CJ.object(["id": .int(456), "full_name": .string(repository),
                                    "private":.bool(false), "owner": .object(["id": .int(owner),"type":.string("Organization")])])
            return try JSONEncoder().encode(record)
        }
        let name = "writing-" + version + ".zip"
        let data = try archive(version)
        let digest = LocalImport.digest(data)
        let asset = "https://github.com/" + repository + "/releases/download/v" + version + "/" + name
        if url == asset { return data }
        if url == asset + ".sha256" { return Data((digest + "  " + name).utf8) }
        guard url == base + "/releases/latest" || url == base + "/releases/tags/v" + version else {
            throw URLError(.badURL)
        }
        let sidecarDigest = LocalImport.digest(Data((digest+"  "+name).utf8))
        let release = CJ.object(["immutable": .bool(false),"tag_name": .string("v" + version), "draft": .bool(false), "prerelease": .bool(false),
            "assets": .array([
                .object(["name": .string(name), "browser_download_url": .string(asset), "digest": .string("sha256:" + digest)]),
                .object(["name": .string(name + ".sha256"), "digest": .string("sha256:" + sidecarDigest), "browser_download_url": .string(asset + ".sha256")])
            ])])
        return try JSONEncoder().encode(release)
    }
}

struct ComponentUpdateTests {
    private struct Fixture {
        let remote = MockReleaseSource()
        let service: AidesService
        let gateway: OperationGateway
        let device = PairedDevice(name: "Desktop")
        let area = Area(name: "Workspace", icon: .book, sortOrder: 0)
        var distribution: ComponentDistribution {
            .init(keys: ["test": remote.key.publicKey.rawRepresentation.base64EncodedString()], fetch: { try await remote.fetch($0) })
        }

        init() async throws {
            let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            let host = try Host(environment: ["AIDES_DATA_DIR": folder.appending(path: "workspace").path,
                                              "AIDES_MODEL_CACHE_DIR": folder.appending(path: "cache").path])
            service = try await AidesService(host: host)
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

        func install(_ name: String) async throws -> InstalledComponent {
            let receipt: CJ
            if name.hasPrefix("Aides-Project/") {
                try await remote.publish()
                receipt = try await perform("install", selection())
            } else {
                receipt = try await perform("install", ["repository": .string(name)])
            }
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

    @Test func disconnectedOfficialIndexNeverBlocksDirectInstallOfIndependentFork() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        await #expect(throws: (any Error).self) { try await f.perform("index") }
        let official = try await f.install("Aides-Project/comp-writing")
        await f.remote.disconnect()
        let fork = try await f.install("Community/fork")
        #expect(official.manifest.id == fork.manifest.id)
        #expect(official.installation != fork.installation && official.github?.official == true && fork.github?.official == false)
        try await f.perform("policy", ["installation": .string(official.storageKey), "updatePolicy": .string("manual")])
        try await f.perform("bind", ["binding": .object(["area": .id(f.area.id), "kind": .string("skill"),
            "entry": .string("example"), "installation": .string(official.storageKey)])])
        let prior = await f.service.store.snapshot()
        let grant = try #require(prior.bindings?.first)
        let before = await f.remote.requests.count
        await f.remote.configure("1.0.1")
        let notices = try await f.check()
        let notice = try #require(notices.first)
        #expect(notices.count == 1 && notice["status"] == .string("available"))
        #expect(notice["installation"] == .string(fork.storageKey))
        let count = await f.remote.requests.count
        #expect(count > before)
        #expect(try await f.check() == notices)
        #expect(await f.remote.requests.count == count)
        let initial = await f.service.store.snapshot()
        #expect(initial.installed?[fork.storageKey]?.digest == fork.digest)
        try await f.perform("install", ["installation": .string(fork.storageKey), "repository": .string("Community/fork"),
            "expectedDigest": try #require(notice["digest"]), "version": .string("1.0.1")])
        let upgraded = await f.service.store.snapshot()
        #expect(upgraded.installed?[fork.storageKey]?.manifest.version == "1.0.1")
        #expect(upgraded.installed?[fork.storageKey]?.generation != fork.generation)
        #expect(upgraded.installed?[official.storageKey]?.digest == official.digest)
        try await f.perform("uninstall", ["installation": .string(fork.storageKey)])
        let final = await f.service.store.snapshot()
        #expect(final.installed?.count == 1 && final.bindings?.first?.id == grant.id)
        #expect(final.bindings?.first?.enabled == true && final.bindings?.first?.version == grant.version)
        #expect(await f.remote.requests.filter { $0 == OfficialCatalog.url }.count == 4)
        #expect(await f.remote.requests.dropFirst(before).allSatisfy { $0.contains("Community/fork") })
    }

    @Test func automaticReplacementCannotCrossActiveGrantsOrChangeRuntimeFiles() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        let repository = "Community/fork"
        let fork = try await f.install(repository)
        try await f.perform("policy", ["installation": .string(fork.storageKey), "updatePolicy": .string("auto")])
        await f.remote.configure("1.0.1")
        #expect(try await f.check().first?["status"] == .string("installed"))
        let current = await f.service.store.snapshot()
        #expect(current.installed?[fork.storageKey]?.manifest.version == "1.0.1")
        await f.remote.configure("1.0.2")
        #expect(try await f.check().first?["status"] == .string("available"))
        let paused = await f.service.store.snapshot()
        #expect(paused.installed?[fork.storageKey]?.manifest.version == "1.0.1")

        await f.remote.configure("1.0.0")
        let official = try await f.install("Aides-Project/comp-writing")
        try await f.perform("policy", ["installation": .string(official.storageKey), "updatePolicy": .string("auto")])
        try await f.perform("bind", ["binding": .object(["area": .id(f.area.id), "kind": .string("skill"),
            "entry": .string("example"), "installation": .string(official.storageKey)])])
        try await f.remote.publish("1.0.1")
        let notices = try await f.check()
        #expect(notices.allSatisfy { $0["status"] == .string("available") })
        #expect(await f.service.store.snapshot().installed?[official.storageKey]?.generation == official.generation)
    }

    @Test func sourceTransferOrChangedBytesFailClosed() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        let fork = try await f.install("Community/fork")
        await f.remote.configure("1.0.1", transferred: true)
        #expect(try await f.check().first?["status"] == .string("blocked"))
        await #expect(throws: (any Error).self) {
            try await f.perform("install", ["installation": .string(fork.storageKey), "repository": .string("Community/fork")])
        }
        await f.remote.configure("1.0.1")
        await #expect(throws: (any Error).self) {
            try await f.perform("install", ["installation": .string(fork.storageKey), "repository": .string("Community/fork"),
                "expectedDigest": .string("different")])
        }
        #expect(await f.service.store.snapshot().installed?[fork.storageKey]?.generation == fork.generation)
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
        try await f.perform("install", ["zip": .string(zip.base64EncodedString())])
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
        #expect(try await f.check().first?["status"] == .string("available"))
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
        try await f.perform("install", ["zip":.string(bytes.base64EncodedString())])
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
        #expect(final.bindings?.first?.enabled == false && final.bindings?.first?.version == grant.version + 1)
        #expect(await f.remote.requests.allSatisfy { $0.hasPrefix("https://registry.aides.dev/") })
    }

    @Test func hostCompatibilityUsesServerBuild() throws {
        #expect(try PackageContract.supports(AidesVersion.current))
        #expect(try PackageContract.supports("0.5.0", host: "0.6.0"))
        #expect(try !PackageContract.supports("0.6.1", host: "0.6.0"))
    }

    /// Set AIDES_VERIFY_REGISTRY to "production" for a public readback or to
    /// an isolated published mirror (test-keyring.json, v1/index.json, packages/).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_VERIFY_REGISTRY"] != nil))
    func verifyFiveOfficialPackages() async throws {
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
        for id in ["library","finance","calendar","github","terminal"] {
            let index = try await f.gateway.manage(.object(["action":.string("index")]), device: f.device.id,
                service: f.service, distribution: source)
            #expect(index["cached"] == .bool(false))
            let entry = try #require(index["entries"]?.list.first { $0["id"] == .string(id) })
            #expect(index["selections"]?[id]?["status"] == .string("installable"))
            var request: [String:CJ] = ["action":.string("install"), "delivery":.string("registry"), "catalogEntry":entry]
            for field in ["workspaceID","deviceID","revision","catalogRevision"] { request[field] = index[field] }
            _ = try await f.gateway.manage(.object(request), device: f.device.id, service: f.service, distribution: source)
            let state = await f.service.store.snapshot()
            let record = try #require(state.installed?.values.first { $0.manifest.id == id })
            #expect(record.github?.official == true && record.digest == entry["digest"]?.text)
            #expect(state.bindings?.isEmpty != false && state.components.connections.isEmpty)
            try f.gateway.registry.verifyContents(record)
            print("Validated", id, record.manifest.version, entry["digest"]?.text ?? "")
        }
        let state = await f.service.store.snapshot()
        #expect(state.installed?.count == 5)
    }
}
