#if DEBUG
import AidesCore
import Foundation
import NIOHTTP1
import Testing
@testable import AidesServer

private func provider(client: OAuthClient = .registered("sample"), issuer: String? = nil) throws -> OAuthProvider {
    try OAuthProvider(id:"demo",origin:"https://example.org",declaration:"main",
                      authorize:"https://origin.test/authorize",token:"https://origin.test/token",
                      revoke:"https://origin.test/revoke",issuer:issuer,client:client,scopes:["list","details"]) { proof in
        try proof.response.field("principal")
    }
}

private func callbackStatus(_ uri: String) async throws -> Int {
    let session = URLSession(configuration:.ephemeral)
    defer { session.invalidateAndCancel() }
    let (_, response) = try await session.data(from:#require(URL(string:uri)))
    return try #require((response as? HTTPURLResponse)?.statusCode)
}

struct OAuthTests {
    @Test func pkce() throws {
        #expect(OAuthProvider.challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk") ==
                "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        #expect(throws:ComponentAdapterError.self) { try provider(client:.registered("")) }
        #expect(throws:ComponentAdapterError.self) { try provider(issuer:"imaps://mail.example.com:993") }
    }

    @Test func callbackBinding() throws {
        func response(_ uri: String, _ host: String = "127.0.0.1:9999") -> OAuthCallback.Response? {
            let head = HTTPRequestHead(version:.http1_1,method:.GET,uri:uri,headers:HTTPHeaders([("Host",host)]))
            return OAuthCallback.response(head,authority:"127.0.0.1:9999",path:"/oauth/demo",state:"nonce",issuer:nil)
        }
        let target = "/oauth/demo?state=nonce&code=ok"
        #expect(response(target) == .code("ok"))
        #expect(response(target,"localhost:9999") == nil)
        #expect(response(target,"127.0.0.1:9988") == nil)
        #expect(response("/oauth/other?state=nonce&code=ok") == nil)
        #expect(response("/oauth/%64emo?state=nonce&code=ok") == nil)
        #expect(response("/oauth/demo?state=nonce&error=access_denied") == .denied)
        for extra in ["&error=no","&iss=other","&code=again","&%73tate=nonce","&access_token=fake","#x"] {
            #expect(response(target + extra) == nil)
        }
    }

    @Test func loopback() async throws {
        let cb = try await OAuthCallback(provider:provider(issuer:"https://origin.test"),expiry:.now + .seconds(5))
        defer { cb.close() }
        let uri = cb.redirect + "?code=a%2Bb&state=" + cb.state
        #expect(try cb.consume() == nil)
        #expect(try await callbackStatus(uri) == 400)
        #expect(try await callbackStatus(uri + "&iss=https://origin.test") == 200)
        #expect(try cb.consume() == .code("a+b"))
        #expect(throws:ComponentAdapterError.self) { try cb.consume() }
        let expired = try await OAuthCallback(provider:provider(),expiry:.now)
        defer { expired.close() }
        #expect(try await callbackStatus(expired.redirect + "?code=ok&state=" + expired.state) == 400)
        #expect(throws:ComponentAdapterError.self) { try expired.consume() }
    }
}

private struct OAuthFixture {
    let root: URL
    let f: AccountFixture
    let workspace: UUID
    let gateway: OperationGateway

    init(_ root: URL) async throws {
        self.root = root
        self.f = try await AccountFixture(root.appending(path:"host"))
        workspace = try #require(await f.service.store.snapshot().workspaceID)
        gateway = OperationGateway(registry:ComponentRegistry(workspace:f.service.host.directory))
    }

    func manage(_ action: String, fields: [String:CJ] = [:], device: UUID? = nil) async throws -> CJ {
        var payload = fields
        payload["action"] = .string(action)
        payload["workspaceID"] = .id(workspace)
        return try await gateway.manage(.object(payload),device:device ?? f.owner.id,service:f.service)
    }

    func begin(_ extra: [String:CJ] = [:], as device: UUID? = nil) async throws -> (CJ,String) {
        var fields = f.registration
        fields["revision"] = .int(await f.service.store.snapshot().contextRevision ?? 0)
        fields["method"] = .string("oauth")
        fields.merge(extra) { _,new in new }
        let data = try await manage("oauthBegin",fields:fields,device:device)
        let url = try #require(URLComponents(string:data.field("authorization")))
        let query = Dictionary(uniqueKeysWithValues:(url.queryItems ?? []).map { ($0.name,$0.value ?? "") })
        #expect(query["code_challenge_method"] == "S256")
        #expect(query["response_type"] == "code")
        #expect(query["code_verifier"] == nil && query["client_secret"] == nil)
        #expect(query["scope"] == "details list")
        let state = try #require(query["state"])
        let callback = try #require(query["redirect_uri"])
        let challenge = try #require(query["code_challenge"])
        try (challenge + "\n" + callback).write(to:root.appending(path:"challenge"),atomically:true,encoding:.utf8)
        return (try #require(data["flow"]),callback + "?state=" + state)
    }

    func authorize() async throws -> HostAccount {
        let (flow,uri) = try await begin()
        #expect(try await callbackStatus(uri + "&code=code%2B%3D%26") == 200)
        let response = try await manage("oauthPoll",fields:["flow":flow])
        let id = try response.identifier("connection")
        await #expect(throws:(any Error).self) { try await manage("oauthPoll",fields:["flow":flow]) }
        return try HostAccount.decode(#require(await f.service.store.snapshot().components.connections[id]))
    }

    func secret(_ account: HostAccount) async throws -> HostAccountSecret {
        try await OAuthCoordinator.current.credential(account,host:f.service.host,store:f.service.store,check:{})
    }

    func read(_ name: String) -> String {
        (try? String(contentsOf:root.appending(path:name),encoding:.utf8)) ?? ""
    }
}

extension OAuthTests {
    private func fixture(_ scenario: String = "default", body: (OAuthFixture) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        try scenario.write(to:root.appending(path:"scenario"),atomically:true,encoding:.utf8)
        let server = Process(), pipe = Pipe()
        let script = URL(filePath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"Fixtures/Transport/loopback.py")
        server.executableURL = URL(filePath:"/usr/bin/python3")
        server.arguments = ["-I",script.path,"oauth"]
        server.currentDirectoryURL = root
        server.standardOutput = pipe
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { stopLoopbackServer(server) }
        let line = String(decoding:pipe.fileHandleForReading.availableData,as:UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in:.whitespacesAndNewlines)))
        let anchor = try Data(contentsOf:root.appending(path:"ca.der"))
        let p = try provider(client:.dynamic(offlineAccess:false) { callback,_,_ in
            #expect(callback.hasPrefix("http://127.0.0.1:") && callback.hasSuffix("/oauth/demo"))
            return "sample"
        })
        let coordinator = OAuthCoordinator(providers:[p],transport:ServiceTransport(loopbackTestAnchor:anchor,port:port))
        try await OAuthCoordinator.$current.withValue(coordinator) { try await body(OAuthFixture(root)) }
    }

    @Test func deviceAndDenial() async throws {
        try await fixture("wrong-user") { x in
            #expect(try await x.manage("oauthProfiles")["profiles"]?.list.count == 1)
            await #expect(throws:(any Error).self) { try await x.begin(as:x.f.remote.id) }
            await #expect(throws:(any Error).self) { try await x.begin(["scopes":.array([.string("extra")])]) }
            await #expect(throws:(any Error).self) { try await x.begin(["token":.string("https://evil.test")]) }
            let (flow,uri) = try await x.begin()
            await #expect(throws:(any Error).self) { try await x.manage("oauthPoll",fields:["flow":flow],device:x.f.remote.id) }
            #expect(try await x.manage("oauthPoll",fields:["flow":flow])["pending"] == .bool(true))
            #expect(try await callbackStatus(uri + "&error=access_denied") == 200)
            #expect(try await x.manage("oauthPoll",fields:["flow":flow])["denied"] == .bool(true))
            let (canceled,_) = try await x.begin()
            _ = try await x.manage("oauthCancel",fields:["flow":canceled])
            await #expect(throws:(any Error).self) { try await x.manage("oauthPoll",fields:["flow":canceled]) }
            let (stale,callback) = try await x.begin()
            #expect(try await callbackStatus(callback + "&code=code%2B%3D%26") == 200)
            try await x.f.service.store.update { try $0.editContext($0.contextRevision ?? 0,device:x.f.owner.id) }
            await #expect(throws:(any Error).self) { try await x.manage("oauthPoll",fields:["flow":stale]) }
            await #expect(throws:(any Error).self) { try await x.authorize() }
            #expect(await x.f.service.store.snapshot().components.connections.isEmpty)
        }
    }

    @Test func concurrentRenewal() async throws {
        try await fixture { x in
            let account = try await x.authorize()
            let old = try x.f.vault.read(account)
            let (_,page) = try await x.f.bind(account,in:x.f.area)
            let probe = ComponentDelivery(testHostHandler:{ request in
                let access = try await request.accountSecret(account,requiring:["list"])
                #expect(access == "access-two")
                return .object(["ok":.bool(true)])
            })
            async let remote = x.f.call(page,"list",using:probe)
            try await withThrowingTaskGroup(of:UUID.self) { tasks in
                for _ in 0..<12 { tasks.addTask { try await x.secret(account).version } }
                var versions = Set<UUID>()
                for try await value in tasks { versions.insert(value) }
                #expect(versions.count == 1 && !versions.contains(old.version))
            }
            let result = try await remote
            #expect(result["data"]?["ok"] == .bool(true))
            #expect(x.read("count") == "1")
            #expect(try x.f.vault.read(account).refresh == "next")
            let reopened = try await AidesService(host:x.f.service.host)
            #expect(try await x.f.call(page,"list",using:probe,on:reopened)["data"]?["ok"] == .bool(true))
            let database = try JSONEncoder().encode(await x.f.service.store.snapshot())
            #expect(database.range(of:Data("access-two".utf8)) == nil)
            let receipt = try await x.f.manage("disconnect",["connection":.id(account.id)],as:x.f.remote.id)
            #expect(receipt["provider"] == .string("accepted"))
            #expect(x.read("revoke") == "latest")
        }
    }

    @Test(arguments:["tenant","scope","unchanged","expired"]) func revoked(_ scenario: String) async throws {
        try await fixture(scenario) { x in
            let account = try await x.authorize()
            let (_,page) = try await x.f.bind(account,in:x.f.area)
            let (_,other) = try await x.f.bind(account,in:x.f.second)
            await #expect(throws:(any Error).self) { try await x.secret(account) }
            let invalid = await x.f.service.store.snapshot()
            #expect(invalid.components.connections.isEmpty)
            #expect(invalid.accountState(account.id) == .reauthorizationRequired)
            #expect(invalid.recoveryBindings(account.id).count == 2)
            #expect(throws:ComponentAdapterError.self) { try x.f.vault.read(account) }
            await #expect(throws:(any Error).self) { try await x.f.call(page) }
            await #expect(throws:(any Error).self) { try await x.f.call(other) }
        }
    }

    @Test(arguments:["default","expired","lost"])
    func serverCustodyAfterDesktopRemoval(_ scenario: String) async throws {
        try await fixture(scenario) { x in
            let grant = try await x.authorize()
            let (_,page) = try await x.f.bind(grant,in:x.f.area)
            let (pending,_) = try await x.begin()
            _ = try await x.f.service.revoke(x.f.owner.id,deviceID:x.f.remote.id)
            #expect(x.read("revoke").isEmpty)
            await #expect(throws:(any Error).self) {
                try await x.manage("oauthPoll",fields:["flow":pending],device:x.f.remote.id)
            }
            await #expect(throws:(any Error).self) { try await x.begin(as:x.f.remote.id) }
            if scenario == "default" {
                let probe = ComponentDelivery(testHostHandler:{ request in
                    let access = try await request.accountSecret(grant,requiring:["list"])
                    #expect(access == "access-two")
                    return .object(["ok":.bool(true)])
                })
                #expect(try await x.f.call(page,"list",using:probe)["data"]?["ok"] == .bool(true))
                let receipt = try await x.f.manage("disconnect",["connection":.id(grant.id)],as:x.f.remote.id)
                #expect(receipt["provider"] == .string("accepted"))
                #expect(x.read("revoke") == "latest")
            } else {
                await #expect(throws:(any Error).self) { try await x.secret(grant) }
                let state = await x.f.service.store.snapshot()
                #expect(state.accountState(grant.id) == .reauthorizationRequired)
                if scenario == "expired" {
                    #expect(state.components.connections[grant.id] == nil)
                    #expect(throws:ComponentAdapterError.self) { try x.f.vault.read(grant) }
                } else {
                    #expect(try x.f.vault.read(grant).refreshPending == true)
                    await #expect(throws:(any Error).self) { try await x.secret(grant) }
                }
            }
            #expect(x.read("count") == "1")
        }
    }

    @Test func lostReply() async throws {
        try await fixture("lost") { x in
            let account = try await x.authorize()
            await #expect(throws:(any Error).self) { try await x.secret(account) }
            let reopened = try await AidesService(host:x.f.service.host)
            await #expect(throws:(any Error).self) {
                try await OAuthCoordinator.current.credential(account,host:reopened.host,store:reopened.store,check:{})
            }
            #expect(x.read("count") == "1")
            #expect(try x.f.vault.read(account).refreshPending == true)
            #expect(await reopened.store.snapshot().components.connections[account.id] != nil)
            #expect(await reopened.store.snapshot().accountState(account.id) == .reauthorizationRequired)
        }
    }

    @Test func preflightFailureKeepsRefreshUsable() async throws {
        try await fixture { x in
            let account = try await x.authorize()
            let old = try x.f.vault.read(account)
            let offline = OAuthCoordinator(providers:[try provider(client:.dynamic(offlineAccess:false) { _,_,_ in "sample" })],
                transport:ServiceTransport(loopbackTestAnchor:try Data(contentsOf:x.root.appending(path:"ca.der")),port:1))
            await #expect(throws:(any Error).self) {
                try await offline.credential(account,host:x.f.service.host,store:x.f.service.store,check:{})
            }
            #expect(try x.f.vault.read(account).version == old.version)
            #expect(await x.f.service.store.snapshot().accountState(account.id) == .active)
            #expect(try await x.secret(account).version != old.version)
            #expect(x.read("count") == "1")
        }
    }

    @Test func pauseAfterRefreshClaimRejectsLateReplyAndDoesNotReplay() async throws {
        try await fixture("slow") { x in
            let grant = try await x.authorize()
            let id = try #require(await x.f.service.store.snapshot().accounts.links[grant.id]?.account)
            let task = Task { try await x.secret(grant) }
            for _ in 0..<200 where x.read("count").isEmpty { try await Task.sleep(for:.milliseconds(10)) }
            try #require(x.read("count") == "1")
            let command: [String:CJ] = ["workspaceID":.id(x.workspace),"account":.id(id),"connection":.id(grant.id)]
            _ = try await x.f.manage("pauseAccount",command.merging(["paused":.bool(true)]) { _,new in new },as:x.f.remote.id)
            #expect(await x.f.service.store.snapshot().accountState(grant.id) == .paused)
            await #expect(throws:(any Error).self) { try await x.secret(grant) }
            _ = try await x.f.manage("pauseAccount",command.merging(["paused":.bool(false)]) { _,new in new })
            await #expect(throws:(any Error).self) { try await task.value }
            let reopened = try await AidesService(host:x.f.service.host)
            #expect(await reopened.store.snapshot().accountState(grant.id) == .reauthorizationRequired)
            #expect(try x.f.vault.read(grant).refreshPending == true)
            await #expect(throws:(any Error).self) {
                try await OAuthCoordinator.current.credential(grant,host:reopened.host,store:reopened.store,check:{})
            }
            #expect(x.read("count") == "1")
        }
    }

    @Test func raceAndOffline() async throws {
        for scenario in ["slow","offline"] {
            try await fixture(scenario) { x in
                let account = try await x.authorize()
                let task = Task { if scenario == "slow" { _ = try await x.secret(account) } }
                if scenario == "slow" {
                    for _ in 0..<100 where x.read("count").isEmpty { try await Task.sleep(for:.milliseconds(10)) }
                    #expect(x.read("count") == "1")
                }
                let receipt = try await x.f.manage("disconnect",["connection":.id(account.id)])
                #expect(receipt["local"] == .string("disconnected"))
                #expect(receipt["provider"] == .string(scenario == "slow" ? "accepted" : "unconfirmed"))
                if scenario == "slow" {
                    await #expect(throws:(any Error).self) { try await task.value }
                    #expect(x.read("revoke") == "latest")
                }
                #expect(await x.f.service.store.snapshot().components.connections.isEmpty)
                #expect(throws:ComponentAdapterError.self) { try x.f.vault.read(account) }
            }
        }
    }
}
#endif
