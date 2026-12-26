#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct AccountFixture {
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
          {"id":"refresh","name":"Refresh","effects":["read","outbound"],"availability":["automation"],"connection":"main",
           "input":{"type":"object"},"output":{"type":"object"},
           "execution":{"adapter":"host","capability":"sync","action":"refresh","version":1,"profile":{"id":"demo"}}},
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
    func manage(_ action:String,_ fields:[String:CJ],as device:UUID? = nil) async throws -> CJ {
        let gateway = OperationGateway(registry:ComponentRegistry(workspace:service.host.directory))
        var payload = fields
        payload["action"] = .string(action)
        payload["hostCapabilities"] = HostCapability.advertisement
        payload["revision"] = .int(await service.store.snapshot().contextRevision ?? 0)
        return try await gateway.manage(.object(payload),device:device ?? owner.id,service:service)
    }

    func connect(_ changes:[String:CJ] = [:], as device:UUID? = nil) async throws -> HostAccount {
        var fields = registration
        fields["secret"] = .string("synthetic-access")
        fields.merge(changes) { _,new in new }
        let response = try await manage("connect",fields,as:device)
        let id = try response.identifier("connection")
        let state = await service.store.snapshot()
        return try HostAccount.decode(#require(state.components.connections[id]))
    }

    func bind(_ account:HostAccount,in area:Area,operation:String = "list") async throws -> (ComponentBinding,ComponentBinding) {
        let raw: [String:CJ] = ["installation":.id(installation),"area":.id(area.id),"kind":.string("connector"),
            "entry":.string("source"),"connection":.id(account.id),"operations":.array([.string("status"),.string(operation),.string("refresh")])]
        _ = try await manage("bind",["binding":.object(raw)],as:remote.id)
        let snapshot = await service.store.snapshot()
        let source = try #require(snapshot.bindings?.last)
        _ = try await manage("bind",["binding":.object(["installation":.id(installation),"area":.id(area.id),
            "kind":.string("view"),"entry":.string("panel"),"connector":.id(source.id)])],as:remote.id)
        let latest = await service.store.snapshot()
        return (source,try #require(latest.bindings?.last))
    }

    func call(_ page:ComponentBinding,_ name:String = "status",using delivery:ComponentDelivery = .init(),
              on server:AidesService? = nil) async throws -> CJ {
        try await (server ?? service).invokePage(.object(["action":.string("invoke"),
            "hostCapabilities":HostCapability.advertisement,"binding":.id(page.id),"version":.int(page.version),
            "area":.id(page.area),"operation":.string(name),"requestID":.id(UUID()),"readOnly":.bool(true),
            "input":.object([:])]),device:remote.id,delivery:delivery)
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
        await #expect(throws:ComponentAdapterError.denied) {
            try await f.vault.replace(next,for:account,expected:original.version,store:store) { _ in
                throw ComponentAdapterError.denied
            }
        }
        #expect(try f.vault.read(account).version == original.version)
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

    @Test func pairedRegistrationAndScopes() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        await #expect(throws:(any Error).self) { try await f.connect(as:UUID()) }
        let invalid: [[String:CJ]] = [
            ["owner":.id(f.owner.id)], ["authorizedBy":.id(f.owner.id)], ["workspaceID":.id(UUID())],
            ["method":.string("oauth")], ["subject":.string("abc\nheader")],
            ["origin":.string("https://other.example")], ["declaration":.string("unbound")],
            ["scopes":.array([])], ["scopes":.array([.string("same"),.string("same")])],
            ["expiresAt":.int(1)], ["privateNetwork":.bool(true)], ["endpoint":.string("http://not-tls.example")],
            ["endpoint":.string("https://user:password@example.org/path")], ["secret":.string("test\r\nheader")]
        ]
        for fields in invalid {
            await #expect(throws:(any Error).self) { try await f.connect(fields,as:f.remote.id) }
        }
        let a = try await f.connect(["endpoint":.string("https://private.example:8000/root/"),"privateNetwork":.bool(true)],as:f.remote.id)
        #expect(a.authorizedBy == f.remote.id && a.owner == f.owner.id)
        let b = try await f.connect(["scopes":.array([.string("list")]),"secret":.string("synthetic-second")])
        let c = try await f.connect(["subject":.string("tenant-two"),"method":.string("appPassword"),"secret":.string("test-password")])
        #expect(a.id != b.id && b.id != c.id)
        await #expect(throws:(any Error).self) { try await f.bind(a,in:f.area,operation:"other") }
        for (principal,expected) in [(a,"synthetic-access"),(b,"synthetic-second"),(c,"test-password")] {
            let (_,page) = try await f.bind(principal,in:f.area)
            let response = try await f.call(page)
            #expect(response["data"] == .object(["status":.string("connected")]))
            let probe = ComponentDelivery(testHostHandler:{ request in
                let account = try await request.account()
                #expect(account == principal)
                #expect(request.device == f.remote.id && account.owner == f.owner.id)
                let access = try await request.accountSecret(account,requiring:["list"])
                #expect(access == expected)
                await #expect(throws:ComponentAdapterError.self) { try await request.credential() }
                await #expect(throws:ComponentAdapterError.self) { try await request.accountSecret(account,requiring:[]) }
                await #expect(throws:ComponentAdapterError.self) { try await request.accountSecret(account,requiring:["write"]) }
                await #expect(throws:ComponentAdapterError.self) { try await request.accountSecret(account == a ? b : a,requiring:["list"]) }
                return .object(["ok":.bool(true)])
            })
            #expect(try await f.call(page,"list",using:probe)["data"]?["ok"] == .bool(true))
        }
        let catalog = try await f.manage("catalog",[:],as:f.remote.id)
        #expect(catalog["connections"]?.list.count == 3)
        let data = try JSONEncoder().encode(catalog)
        for text in ["synthetic-access","synthetic-second","test-password","tenant-one","private.example",a.generation.uuidString] {
            #expect(data.range(of:Data(text.utf8)) == nil)
        }
        let database = try JSONEncoder().encode(await f.service.store.snapshot())
        #expect(database.range(of:Data("synthetic-access".utf8)) == nil)
    }

    @Test func areaDetachRotationAndOfflineDisconnect() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let a = try await f.connect()
        let b = try await f.connect(["subject":.string("tenant-two")])
        let (one,p1) = try await f.bind(a,in:f.area)
        let (two,p2) = try await f.bind(a,in:f.second)
        let (_,p3) = try await f.bind(b,in:f.second)
        _ = try await f.manage("remove",["binding":.id(one.id)],as:f.remote.id)
        await #expect(throws:(any Error).self) { try await f.call(p1) }
        #expect(try await f.call(p2)["status"] == .string("ok"))
        var fields: [String:CJ] = ["connection":.id(a.id),"secret":.string("rotated"),"scopes":.array([.string("broader")])]
        await #expect(throws:(any Error).self) { try await f.manage("rotateAccount",fields) }
        fields["scopes"] = .array([.string("list")])
        await #expect(throws:(any Error).self) { try await f.manage("rotateAccount",fields,as:UUID()) }
        let receipt = UUID()
        _ = try await f.manage("automate",["binding":.id(two.id),"name":.string("Test"),"operation":.string("refresh"),
            "budget":.int(5),"network":.bool(true),"trigger":.string("schedule"),"schedule":.string("14:45"),
            "input":.object([:]),"timeZone":.string("UTC")],as:f.remote.id)
        try await f.service.store.update { state in
            let key = try #require(state.components.rules.keys.first)
            var rule = try state.automation(#require(state.components.rules[key]))
            rule.result = .object(["cache":.string("private")])
            rule.etag = "old"
            try rule.enqueue(key:"pending",now:0)
            state.components.rules[key] = try .encoding(rule)
            state.components.receipts[receipt] = .object(["binding":.id(two.id),"status":.string("waiting"),"payload":.object([:])])
        }
        _ = try await f.manage("rotateAccount",fields,as:f.remote.id)
        let state = await f.service.store.snapshot()
        #expect(state.components.receipts[receipt]?["status"] == .string("denied"))
        #expect(state.components.receipts[receipt]?["payload"] == nil)
        let revoked = try state.automation(#require(state.components.rules.values.first))
        #expect(!revoked.enabled && revoked.status == .revoked && revoked.pending.isEmpty)
        #expect(revoked.etag == nil && revoked.result == nil)
        let updated = try HostAccount.decode(#require(state.components.connections[a.id]))
        #expect(updated.owner == f.owner.id && updated.authorizedBy == f.remote.id)
        #expect(updated.generation != a.generation && updated.scopes == ["list"])
        #expect(throws:ComponentAdapterError.self) { try f.vault.read(a) }
        #expect(try f.vault.read(updated).access == "rotated")
        await #expect(throws:(any Error).self) { try await f.call(p2) }
        let (_,p4) = try await f.bind(updated,in:f.second)
        let result = try await f.manage("disconnect",["connection":.id(a.id)],as:f.remote.id)
        #expect(result["provider"] == .string("notRequested"))
        #expect(throws:ComponentAdapterError.self) { try f.vault.read(updated) }
        await #expect(throws:(any Error).self) { try await f.call(p4) }
        #expect(try await f.call(p3)["status"] == .string("ok"))
        let reopened = try await AidesService(host:f.service.host)
        #expect(try await f.call(p3,on:reopened)["data"]?["status"] == .string("connected"))
        await #expect(throws:(any Error).self) { try await f.call(p4,on:reopened) }
        _ = try await reopened.revoke(f.owner.id)
        #expect(try f.vault.read(b).access == "synthetic-access")
        #expect(try await f.call(p3,on:reopened)["data"]?["status"] == .string("connected"))
        // Disconnect still retires the binding and deletes its secret.
        let revision = try #require(await reopened.store.snapshot().contextRevision)
        let gateway = OperationGateway(registry:ComponentRegistry(workspace:reopened.host.directory))
        _ = try await gateway.manage(.object(["action":.string("disconnect"),"connection":.id(b.id),
            "revision":.int(revision),"workspaceID":.id(b.workspace)]),device:f.remote.id,service:reopened)
        #expect(throws:ComponentAdapterError.self) { try f.vault.read(b) }
        await #expect(throws:(any Error).self) { try await f.call(p3,on:reopened) }
    }

    @Test func confirmedRevocationDropsLateResultAndUninstallCleansRemainingSecrets() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let a = try await f.connect(), b = try await f.connect()
        let (_,page) = try await f.bind(a,in:f.area)
        let probe = ComponentDelivery(testHostHandler:{ request in
            let principal = try await request.account()
            _ = try await request.accountSecret(principal,requiring:["list"])
            try await request.invalidateAccount(principal)
            return .object(["ok":.bool(true)])
        })
        await #expect(throws:(any Error).self) { try await f.call(page,"list",using:probe) }
        #expect(throws:ComponentAdapterError.self) { try f.vault.read(a) }
        #expect(try f.vault.read(b).access == "synthetic-access")
        _ = try await f.manage("uninstall",["installation":.id(f.installation)])
        #expect(throws:ComponentAdapterError.self) { try f.vault.read(b) }
    }

    @Test func expiredAndMissingCredentialsDoNotAuthorizeUse() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let expiry = Int(Date.now.timeIntervalSince1970) + 2
        let a = try await f.connect(["expiresAt":.int(expiry)])
        let (_,page) = try await f.bind(a,in:f.area)
        try await Task.sleep(for:.seconds(2))
        #expect(try await f.call(page)["data"]?["status"] == .string("expired"))
        await #expect(throws:ComponentAdapterError.denied) { try await f.call(page,"list") }
        try f.vault.remove(a.generation)
        #expect(try await f.call(page)["data"]?["status"] == .string("unavailable"))
    }
}
#endif
