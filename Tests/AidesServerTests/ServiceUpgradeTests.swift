#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// Three signed revisions: baseline, draft (same versions, changed bytes),
/// and a versioned upgrade. ZIP roots differ because names collide by design.
/// All distribution reads are file-backed, including trust refreshes.
private struct ServiceMirror {
    let root: URL
    let keys: [String:String]

    init() throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_SERVICE_UPGRADE_MIRROR"])
        root = URL(filePath:path)
        keys = try JSONDecoder().decode([String:String].self,
            from:Data(contentsOf:root.appending(path:"upgrade/test-mirror/test-keyring.json")))
    }

    func source(_ stage:String, corrupt:String? = nil) -> ComponentDistribution {
        ComponentDistribution(keys:keys) { url in
            let prefix = "https://registry.aides.dev/"
            guard url.hasPrefix(prefix), !url.contains("..") else { throw URLError(.badURL) }
            let path = String(url.dropFirst(prefix.count))
            if path == "v2/index.json" {
                return try Data(contentsOf:root.appending(path:"upgrade/test-mirror/v2/\(stage).json"))
            }
            guard path.hasPrefix("packages/") && path.hasSuffix(".zip") else { throw URLError(.badURL) }
            let folder = stage == "old" ? "old" : "upgrade"
            var data = try Data(contentsOf:root.appending(path:"\(folder)/test-mirror/\(path)"))
            if let corrupt, path.hasPrefix("packages/\(corrupt)/") { data.removeLast() }
            return data
        }
    }
}

struct ServiceUpgradeTests {
    private let request = CJ.object(["action":.string("index"),"hostCapabilities":HostCapability.advertisement])

    private func choice(_ index:CJ, _ entry:CJ, revision:Int) throws -> CJ {
        let target = try #require(index["selections"]?[entry.field("id")])
        var input: [String:CJ] = ["action":.string("install"),"delivery":.string("registry"),
            "catalogEntry":entry,"hostCapabilities":HostCapability.advertisement,"revision":.int(revision)]
        for key in ["workspaceID","deviceID","catalogRevision","registryVersion"] { input[key] = index[key] }
        for key in ["installation","generation"] { input[key] = target[key] }
        return .object(input)
    }

    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_SERVICE_UPGRADE_MIRROR"] != nil))
    func signedServiceUpgradePreservesPATButNeverRegrantsAccess() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let mirror = try ServiceMirror()
        let f = try await AccountFixture(root)
        let gateway = OperationGateway(registry:ComponentRegistry(workspace:f.service.host.directory))
        let store = f.service.store
        func send(_ command:CJ, _ stage:String, corrupt:Bool = false) async throws -> CJ {
            try await gateway.manage(command,device:f.remote.id,service:f.service,
                distribution:mirror.source(stage,corrupt:corrupt ? "github" : nil))
        }
        func github(_ catalog:CJ) throws -> CJ {
            try #require(catalog["entries"]?.list.first { $0["id"] == .string("github") })
        }
        let catalog = try await send(request,"old")
        let initial = try choice(catalog,github(catalog),revision:catalog["revision"]?.intValue ?? 0)
        let installed = try await send(initial,"old")
        let id = try installed.identifier("installation")
        let key = id.uuidString
        let before = try #require(await store.snapshot().installed?[key])
        try #require(GitHubAppOAuth.trusted(before,installation:id))
        let workspace = try #require(await store.snapshot().workspaceID)
        let installation = CJ.id(id), area = CJ.id(f.area.id)
        let generation = try installed.identifier("generation")
        let revision = await store.snapshot().contextRevision ?? 0
        _ = try await send(.object(["action":.string("join"),"workspaceID":.id(workspace),"area":area,
            "installation":installation,"generation":.id(generation),"revision":.int(revision)]),"old")
        let pat = try await f.manage("connect",["workspaceID":.id(workspace),"installation":installation,
            "entry":.string("repository"),"name":.string("Fixture"),"origin":.string(GitHubAppOAuth.origin),
            "secret":.string(UUID().uuidString)],as:f.remote.id).identifier("connection")
        var fields: [String:CJ] = ["installation":installation,"entry":.string("repository"),
            "kind":.string("connector"),"area":area,"connection":.id(pat),
            "resources":.array([.string("org/demo")]),"operations":.array([.string("open-pulls"),.string("pull-page")])]
        _ = try await f.manage("bind",["binding":.object(fields)],as:f.remote.id)
        let active = await store.snapshot()
        let binding = try #require(active.bindings?.last)
        _ = try active.activeBinding(binding.id)
        let row = try #require(active.components.connections[pat])
        try #require(row["method"] == nil && row["httpGeneration"] != nil)
        let account = try #require(active.accounts.links[pat]?.account)
        let status = ["workspaceID":CJ.id(workspace),"connection":.id(pat)]
        _ = try await f.manage("pauseAccount",status.merging(["account":.id(account),"paused":.bool(true)]) { _,v in v })
        let paused = await store.snapshot()
        #expect(paused.accountState(pat) == .paused)
        let draft = try await send(request,"index")
        #expect(draft["selections"]?["github"]?["status"] == .string("blocked"))
        let denied = try choice(draft,github(draft),revision:paused.contextRevision ?? 0)
        await #expect(throws:(any Error).self) { try await send(denied,"index") }
        let release = try await send(request,"upgrade")
        try #require(release["selections"]?["github"]?["status"] == .string("available"))
        let updates = try await f.service.componentUpdates.scan(.explicit,service:f.service,gateway:gateway,
                                                                 distribution:mirror.source("upgrade"))
        try #require(updates.count == 1 && updates.first?["status"] == .string("review"))
        let replace = try choice(release,github(release),revision:paused.contextRevision ?? 0)
        await #expect(throws:(any Error).self) { try await send(replace,"upgrade",corrupt:true) }
        let intact = await store.snapshot()
        #expect(intact.accounts == paused.accounts && intact.components.connections[pat] == row)
        #expect(intact.installed?[key]?.generation == before.generation)
        #expect(intact.bindings?.last?.generation == binding.generation)
        try gateway.registry.verifyContents(before)
        _ = try await send(replace,"upgrade")
        let reopened = try await AidesService(host:f.service.host)
        let upgraded = await reopened.store.snapshot()
        let current = try #require(upgraded.installed?[key])
        let expected = try github(release).field("digest")
        #expect(current.generation != before.generation && current.digest == expected)
        try gateway.registry.verifyContents(current)
        #expect(upgraded.accountState(pat) == .paused && upgraded.components.connections[pat] == row)
        #expect(upgraded.componentMembership == paused.componentMembership)
        let retired = try #require(upgraded.bindings?.first { $0.id == binding.id })
        #expect(!retired.enabled && !retired.eligible && retired.generation != binding.generation)
        #expect(throws:(any Error).self) { try f.vault.httpKey(for:pat,in:upgraded) }
        let replay = try await send(request,"old")
        #expect(replay["cached"] == .bool(true) && replay["catalogRevision"] == release["catalogRevision"])
        _ = try await f.manage("pauseAccount",status.merging(["account":.id(account),"paused":.bool(false)]) { _,v in v })
        let resumed = await store.snapshot()
        #expect(throws:(any Error).self) { try resumed.activeBinding(binding.id) }
        #expect(try !f.vault.httpKey(for:pat,in:resumed).isEmpty)
        fields["operations"] = .array([.string("inspect"),.string("comments")])
        _ = try await f.manage("bind",["binding":.object(fields)],as:f.remote.id)
        let rebound = await store.snapshot()
        let connector = try #require(rebound.bindings?.last)
        _ = try rebound.activeBinding(connector.id)
        let settings = try #require(rebound.components.settings[connector.id])
        #expect(settings["connection"] == .id(pat) && settings["githubRepository"] == nil)
        #expect(Set(settings["operations"]?.strings ?? []) == ["inspect","comments"])
        #expect(rebound.components.connections[pat] == row)
        _ = try await f.manage("uninstall",["installation":installation],as:f.remote.id)
        let removed = await store.snapshot()
        #expect(removed.installed?[key] == nil && removed.accounts.links[pat] == nil)
        #expect(removed.components.connections[pat] == nil && removed.bindings?.contains { $0.component == key } != true)
        // Even an old in-memory snapshot may no longer read the retired file.
        #expect(throws:(any Error).self) { try f.vault.httpKey(for:pat,in:rebound) }
    }

    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_SERVICE_UPGRADE_MIRROR"] != nil))
    func signedCatalogKeepsEveryInstallationAndRejectsSameVersionSubstitution() async throws {
        let mirror = try ServiceMirror()
        let f = try await ComponentUpdateTests.Fixture()
        defer { f.dispose() }
        func send(_ command:CJ, _ stage:String, corrupt:String? = nil) async throws -> CJ {
            try await f.gateway.manage(command,device:f.device.id,service:f.service,
                                       distribution:mirror.source(stage,corrupt:corrupt))
        }
        let baseline = try await send(request,"old")
        let entries = try #require(baseline["entries"]?.list)
        for entry in entries {
            let revision = await f.service.store.snapshot().contextRevision ?? 0
            let receipt = try await send(choice(baseline,entry,revision:revision),"old")
            let key = try receipt.field("installation")
            let item = try #require(await f.service.store.snapshot().installed?[key])
            try await f.join(item)
        }
        try await f.migrateLegacyPause(in: f.area.id)
        let state = await f.service.store.snapshot()
        let installed = try #require(state.installed)
        try #require(installed.count == entries.count)
        let draft = try await send(request,"index")
        let current = try #require(draft["entries"]?.list)
        try #require(current.count == entries.count)
        var changed = Set<String>()
        for previous in entries {
            let id = try previous.field("id")
            let item = try #require(current.first { $0["id"] == .string(id) })
            let collision = previous["digest"] != item["digest"]
            #expect(previous["version"] == item["version"])
            #expect(draft["selections"]?[id]?["status"] == .string(collision ? "blocked" : "installed"))
            if collision { changed.insert(id) }
        }
        try #require(!changed.isEmpty)
        let draftRows = try await f.service.componentUpdates.scan(.explicit,service:f.service,gateway:f.gateway,
                                                                   distribution:mirror.source("index"))
        #expect(draftRows.count == entries.count && draftRows.filter { $0["status"] == .string("blocked") }.count == changed.count)
        let release = try await send(request,"upgrade")
        let upgrades = try #require(release["entries"]?.list)
        try #require(upgrades.count == entries.count)
        for (key, old) in installed {
            let id = old.manifest.id
            let entry = try #require(upgrades.first { $0["id"] == .string(id) })
            if !changed.contains(id) {
                #expect(release["selections"]?[id]?["status"] == .string("installed"))
                try f.gateway.registry.verifyContents(old)
                continue
            }
            try #require(release["selections"]?[id]?["status"] == .string("available"))
            let revision = await f.service.store.snapshot().contextRevision ?? 0
            let command = try choice(release,entry,revision:revision)
            await #expect(throws:(any Error).self) { try await send(command,"upgrade",corrupt:id) }
            let intact = await f.service.store.snapshot()
            #expect(intact.contextRevision == revision && intact.installed?[key]?.generation == old.generation)
            try f.gateway.registry.verifyContents(old)
            let receipt = try await send(command,"upgrade")
            #expect(receipt["installation"] == .string(key))
            let item = try #require(await f.service.store.snapshot().installed?[key])
            #expect(item.github?.repositoryID == old.github?.repositoryID && item.generation != old.generation)
            #expect(item.manifest.version == entry["version"]?.text && item.digest == entry["digest"]?.text)
            try f.gateway.registry.verifyContents(item)
        }
        let restarted = try await AidesService(host:f.service.host)
        let after = await restarted.store.snapshot()
        #expect(after.installed?.count == installed.count)
        #expect(after.componentMembership == state.componentMembership && after.componentsEnabled(f.area.id))
        #expect(after.components.pauseMigrationNotices == state.components.pauseMigrationNotices)
        let retained = try #require(after.components.activationChoices)
        #expect(retained.allSatisfy { !$0.enabled })
        #expect(Set(retained.map { $0.installation.uuidString }) == Set(installed.keys))
        #expect(after.components.connections.isEmpty && after.bindings?.isEmpty != false)
        for (key, old) in installed where !changed.contains(old.manifest.id) {
            #expect(after.installed?[key]?.generation == old.generation)
        }
        let rows = try await restarted.componentUpdates.scan(.explicit,service:restarted,gateway:f.gateway,
                                                              distribution:mirror.source("upgrade"))
        #expect(rows.count == entries.count && rows.allSatisfy { $0["status"] == .string("current") })
        print("Verified signed upgrades: \(entries.count) installed, \(changed.count) conflicts, corruptions and retries.")
    }
}
#endif
