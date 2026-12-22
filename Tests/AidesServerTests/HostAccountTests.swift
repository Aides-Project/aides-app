#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

private struct AccountFixture {
    let service: AidesService
    let owner = PairedDevice(name:"Host")
    let remote = PairedDevice(name:"Viewer")
    let area = Area(name:"Area",icon:.book,sortOrder:0)
    let second = Area(name:"Second",icon:.book,sortOrder:1)
    let installation: UUID
    var vault: HostAccountVault { HostAccountVault(host:service.host) }

    init(_ root: URL) async throws {
        let host = try Host(environment:["AIDES_DATA_DIR":root.path])
        service = try await AidesService(host:host)
        let manifest = #"""
        {"id":"demo","name":"Demo","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
         "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}],
         "views":[{"id":"panel","name":"Panel","entry":"views/panel.json","requires":["connector:source"]}]}
        """#
        let body = #"""
        {"connections":[{"id":"main","origin":"https://example.org"},{"id":"other","origin":"https://example.org"}],
         "operations":[
          {"id":"status","name":"Status","effects":["read"],"availability":["view","agent"],"connection":"main",
           "input":{"type":"object"},"output":{"type":"object","properties":{"status":{"type":"string"}}},
           "execution":{"adapter":"host","capability":"account","action":"status","version":1}},
          {"id":"list","name":"List","effects":["read","outbound"],"availability":["view"],"connection":"main",
           "input":{"type":"object"},"output":{"type":"object","properties":{"ok":{"type":"boolean"}}},
           "execution":{"adapter":"host","capability":"service","action":"read","version":1,"profile":{"id":"demo"}}},
          {"id":"other","name":"Other","effects":["read"],"availability":["view"],"connection":"other",
           "input":{"type":"object"},"output":{"type":"object"},
           "execution":{"adapter":"host","capability":"account","action":"status","version":1}}]}
        """#
        let view = #"""
        {"title":"Panel","dataSources":[{"id":"status","operation":"status"},{"id":"list","operation":"list"}],
         "layout":[{"type":"text","text":"Panel"}]}
        """#
        let archive = LocalImport(source:"test",files:["component.json":Data(manifest.utf8),
            "connector/source.json":Data(body.utf8),"views/panel.json":Data(view.utf8)])
        installation = try await service.store.update { [owner,remote,area,second] state in
            state.app.devices += [owner,remote]
            var profile = DeviceProfile(owner.id,alias:"Host",enabled:false)
            profile.verifiedHost = true
            state.devices = DeviceBoard()
            state.devices?.host = owner.id
            state.devices?.profiles = [profile]
            state.app.areas += [area,second]
            try ComponentRegistry(workspace:host.directory).install(archive,state:&state)
            let id = try #require(state.installed?.values.first?.installation)
            state.components.areaMembers = [area.id:[id.uuidString],second.id:[id.uuidString]]
            return id
        }
    }

    var registration: [String:CJ] {
        ["installation":.id(installation),"hostCapabilities":HostCapability.advertisement,
         "entry":.string("source"),"origin":.string("https://example.org"),"declaration":.string("main"),
         "name":.string("Same name"),"method":.string("token"),"subject":.string("tenant-one"),
         "scopes":.array([.string("list"),.string("details")])]
    }
}

struct HostAccountTests {
    @Test func privateStorageAndRefreshCAS() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let store = f.service.store
        var fields = f.registration
        fields["method"] = .string("oauth")
        let account = try HostAccount(registration:.object(fields),id:UUID(),generation:UUID(),
                                      owner:f.owner.id,state:await store.snapshot(),oauth:true)
        let original = try HostAccountSecret(access:"test-access",refresh:"test-refresh")
        try f.vault.stage(original,for:account)
        #expect(throws:ComponentAdapterError.self) { try f.vault.stage(original,for:account) }
        let file = root.appending(path:"credentials/host-accounts/" + account.generation.uuidString)
        let attr = try FileManager.default.attributesOfItem(atPath:file.path)
        #expect((attr[.posixPermissions] as? Int) == 0o600)
        try await store.update { state in state.components.connections[account.id] = try CJ.encoding(account) }
        let next = try HostAccountSecret(access:"other-access",refresh:"other-refresh")
        let wins = await withTaskGroup(of:Bool.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    do {
                        try await f.vault.replace(next,for:account,expected:original.version,store:store)
                        return true
                    } catch { return false }
                }
            }
            var wins = 0
            for await won in group where won { wins += 1 }
            return wins
        }
        #expect(wins == 1)
        #expect(try f.vault.read(account).version == next.version)
        try f.vault.reconcile(await store.snapshot())
        #expect(try f.vault.read(account).refresh == next.refresh)
        try await store.update { state in state.components.connections[account.id] = nil }
        await #expect(throws:ComponentAdapterError.self) {
            try await f.vault.replace(original,for:account,expected:next.version,store:store)
        }
        try f.vault.reconcile(await store.snapshot())
        #expect(!FileManager.default.fileExists(atPath:file.path))
    }

    @Test func wrongOwnerAndSymlinkRefused() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let state = await f.service.store.snapshot()
        func account(_ owner:UUID) throws -> HostAccount {
            try HostAccount(registration:.object(f.registration),id:UUID(),generation:UUID(),owner:owner,state:state)
        }
        #expect(throws:ComponentAdapterError.self) { try account(f.remote.id) }
        let principal = try account(f.owner.id)
        let target = root.appending(path:"unrelated")
        try FileManager.default.createDirectory(at:target,withIntermediateDirectories:false)
        try FileManager.default.createSymbolicLink(at:root.appending(path:"credentials"),withDestinationURL:target)
        #expect(throws:ComponentAdapterError.self) { try f.vault.stage(HostAccountSecret(access:"test"),for:principal) }
        #expect(try FileManager.default.contentsOfDirectory(atPath:target.path).isEmpty)
    }
}
#endif
