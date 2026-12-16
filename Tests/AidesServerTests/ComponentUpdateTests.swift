import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor MockReleaseSource {
    private var version = "1.0.0"
    private var transferred = false
    private var index: CJ?
    private var officialID = 123
    private var immutable = true

    func publish(_ entries:[CJ], repositoryID:Int = 123, immutable:Bool = true) {
        index = .object(["schemaVersion":.int(1),"entries":.array(entries)])
        officialID = repositoryID
        self.immutable = immutable
    }
    private(set) var requests: [String] = []
    func configure(_ version: String, transferred: Bool = false) {
        self.version = version
        self.transferred = transferred
    }

    func fetch(_ url: String) throws -> Data {
        requests.append(url)
        if url.hasPrefix("https://raw.githubusercontent.com/") {
            guard let index else { throw URLError(.notConnectedToInternet) }
            return try JSONEncoder().encode(index)
        }
        let official = url.contains("Aides-Project/")
        let repository = official ? "Aides-Project/comp-writing" : "Community/fork"
        let base = "https://api.github.com/repos/" + repository
        if url == base {
            let owner = official ? 368857922 : transferred ? 1002 : 1001
            let record = CJ.object(["id": .int(official ? officialID : 456), "full_name": .string(repository),
                                    "private":.bool(false), "owner": .object(["id": .int(owner),"type":.string("Organization")])])
            return try JSONEncoder().encode(record)
        }
        let name = "writing-" + version + ".zip"
        let file = version == "1.0.0" ? "ComponentContract/writing.zip" : "ComponentUpdates/" + name
        let data = try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Fixtures/" + file))
        let digest = LocalImport.digest(data)
        let asset = "https://github.com/" + repository + "/releases/download/v" + version + "/" + name
        if url == asset { return data }
        if url == asset + ".sha256" { return Data((digest + "  " + name).utf8) }
        guard url == base + "/releases/latest" || url == base + "/releases/tags/v" + version else {
            throw URLError(.badURL)
        }
        let sidecarDigest = LocalImport.digest(Data((digest+"  "+name).utf8))
        let release = CJ.object(["immutable": .bool(official && immutable),"tag_name": .string("v" + version), "draft": .bool(false), "prerelease": .bool(false),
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
        var distribution: ComponentDistribution { .init(fetch: { try await remote.fetch($0) }) }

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

        func install(_ name: String) async throws -> InstalledComponent {
            try await perform("install", ["repository": .string(name)])
            let state = await service.store.snapshot()
            return try #require(state.installed?.values.first { $0.github?.repository == name })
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
        #expect(await f.remote.requests.filter { $0.contains("index-v1") }.count == 1)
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
        await f.remote.configure("1.0.1")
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

    @Test func catalogPinsRepositoryIdentityReleaseAndReviewedBytes() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        let repo = "Aides-Project/comp-writing"
        let digest = "11594ba753939733ad18886b40aa659e8b2a3d0ecfd8468c1dc9aba357aa1f73"
        let fields: [String:CJ] = ["id":.string("writing"),"name":.string("Writing"),
            "ownerID":.int(368857922),"repositoryID":.int(123),"repository":.string(repo),
            "version":.string("1.0.0"),"minAidesVersion":.string("0.5.0"),
            "filename":.string("writing-1.0.0.zip"),"digest":.string(digest)]
        let entry = CJ.object(fields)
        let request: [String:CJ] = ["repository":.string(repo),"version":.string("1.0.0"),
                                     "digest":.string(digest),"catalogEntry":entry]
        await f.remote.publish([entry],repositoryID:333)
        await #expect(throws:(any Error).self) { try await f.perform("install",request) }
        await f.remote.publish([entry],immutable:false)
        await #expect(throws:(any Error).self) { try await f.perform("install",request) }
        await #expect(throws:(any Error).self) { try await f.install(repo) }
        await f.remote.publish([entry,entry])
        await #expect(throws:(any Error).self) { try await f.perform("install",request) }
        await f.remote.publish([])
        await #expect(throws:(any Error).self) { try await f.perform("install",request) }
        await f.remote.publish([entry])
        for field in ["id","filename","digest","repositoryID","minAidesVersion"] {
            var changed = fields
            changed[field] = .string("modified")
            let altered = request.merging(["catalogEntry":.object(changed)]) { _,new in new }
            await #expect(throws:(any Error).self) { try await f.perform("install",altered) }
        }
        #expect(await f.service.store.snapshot().installed?.isEmpty != false)
        try await f.perform("install",request)
        let state = await f.service.store.snapshot()
        #expect(state.installed?.values.first?.github?.repositoryID == 123)
        #expect(state.installed?.values.first?.digest == digest)
    }
}
