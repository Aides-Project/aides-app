#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct OAuthGrantTests {
    func fixture(mode: String = "oauth", _ body: (URL, ServiceTransport) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        let server = Process(), pipe = Pipe()
        let script = URL(filePath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"Fixtures/Transport/loopback.py")
        server.executableURL = URL(filePath:"/usr/bin/python3")
        server.arguments = ["-I",script.path,mode]
        server.currentDirectoryURL = root
        server.standardOutput = pipe
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { stopLoopbackServer(server) }
        let line = String(decoding:pipe.fileHandleForReading.availableData,as:UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in:.whitespacesAndNewlines)))
        let anchor = try Data(contentsOf:root.appending(path:"ca.der"))
        let transport = ServiceTransport(loopbackTestAnchor:anchor,port:port)
        try await body(root,transport)
    }

    @Test func failedVerificationRevokesIssuedGrant() async throws {
        try await fixture { root,transport in
            let provider = try OAuthProvider(id:"demo",origin:"https://example.org",declaration:"main",
                authorize:"https://origin.test/authorize",token:"https://origin.test/token",
                revoke:"https://origin.test/revoke",client:.registered("sample"),scopes:["list","details"]) {
                    try $0.response.field("principal")
                }
            let f = try await AccountFixture(root.appending(path:"workspace"))
            var fields = f.registration
            fields["method"] = .string("oauth")
            let account = try HostAccount(registration:.object(fields),id:UUID(),generation:UUID(),
                                          owner:f.owner.id,state:await f.service.store.snapshot(),oauth:true)
            let callback = try await OAuthCallback(provider:provider,expiry:.now + .seconds(30))
            defer { callback.close() }
            let (_,registration) = try await provider.begin(account,callback:callback,transport:transport)
            let challenge = OAuthProvider.challenge(callback.verifier) + "\n" + callback.redirect
            try Data(challenge.utf8).write(to:root.appending(path:"challenge"))
            try Data("wrong-user".utf8).write(to:root.appending(path:"scenario"))
            await #expect(throws:ComponentAdapterError.denied) {
                try await provider.exchange(.code("code+=&",callback),account:account,
                                            registration:registration,transport:transport)
            }
            let result = try String(contentsOf:root.appending(path:"revoke"),encoding:.utf8)
            #expect(result == "old")
            #expect(await f.service.store.snapshot().components.connections.isEmpty)
        }
    }

    struct Example {
        let workspace: UUID
        let installation: UUID
        let owner: UUID

        init(workspace: UUID = UUID(), installation: UUID = UUID(), owner: UUID = UUID()) {
            self.workspace = workspace
            self.installation = installation
            self.owner = owner
        }

        func provider(revision: Int = 1, epoch: Int = 1, changes: [String:CJ] = [:]) throws -> OAuthProvider {
            let data = try Data(contentsOf:URL(filePath:#filePath).deletingLastPathComponent()
                .deletingLastPathComponent().appending(path:"Fixtures/OAuthService/payload.json"))
            let snapshot = try ComponentJSONDocument.decode(data,path:"profile")
            var row = try #require(snapshot["profiles"]?.list.first?.objectValue)
            row["revision"] = .int(revision)
            row.merge(changes) { _,new in new }
            return try OAuthProvider.standardAdapter(OAuthServiceProfile(.object(row)),epoch:epoch,
                                                     workspace:workspace,installation:installation)
        }

        func account(_ subject: String) throws -> HostAccount {
            try HostAccount.decode(.object(["id":.id(UUID()),"generation":.id(UUID()),
                "workspace":.id(workspace),"owner":.id(owner),"installation":.id(installation),
                "entry":.string("demo"),"declaration":.string("demo"),"origin":.string("https://api.example.com"),
                "name":.string("Demo"),"subject":.string(subject),"method":.string("oauth"),
                "privateNetwork":.bool(false),"permissions":.array([.string("read")])]))
        }

        func authorize(_ root: URL, _ transport: ServiceTransport, _ mode: String,
                       check: @escaping @Sendable () async throws -> Void = {}) async throws -> HostAccountSecret {
            let changes: [String:CJ] = ["key","alias"].contains(mode) ? ["identityField":.string("Key")] : [:]
            let adapter = try provider(changes:changes)
            let account = try account("oauth")
            let callback = try await OAuthCallback(provider:adapter,expiry:.now + .seconds(30))
            defer { callback.close() }
            let (url,registration) = try await adapter.begin(account,callback:callback,transport:transport)
            #expect(URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems?.first {
                $0.name == "scope"
            }?.value == "items.read")
            let challenge = OAuthProvider.challenge(callback.verifier) + "\n" + callback.redirect
            try Data(challenge.utf8).write(to:root.appending(path:"challenge"))
            try Data(("standard-" + mode).utf8).write(to:root.appending(path:"scenario"))
            return try await adapter.exchange(.code("code+=&",callback),account:account,
                                              registration:registration,transport:transport,check:check)
        }
    }

    @Test func standardGrantPinsIdentityScopeAndContinuousRevision() async throws {
        try await fixture { root,transport in
            let f = Example()
            let account = try f.account("trusted-user")
            let grant = try await f.authorize(root,transport,"normal")
            let registration = try #require(grant.oauth)
            #expect(registration.standard?.revision == 1)
            #expect(registration.standard?.scopes == ["items.read"])
            #expect(registration.verifiedSubject == account.subject)
            let provider = try f.provider()
            let updated = try f.provider(revision:2,changes:["name":.string("Renamed")])
            #expect(provider.sameAuthorization(as:updated))
            #expect(updated.accepts(grant,for:account))
            #expect(try !updated.accepts(grant,for:f.account("unrelated")))
            #expect(try !Example().provider().accepts(grant,for:account))
            let stale = try f.provider(revision:3,epoch:3)
            #expect(!stale.sameAuthorization(as:provider))
            #expect(!stale.accepts(grant,for:account))
            for key in ["identityPath","tokenURL","revocationURL","clientID"] {
                let value = ["identityPath":"/v1/new","clientID":"new"][key] ?? "https://auth.example.com/new"
                let changed = try f.provider(revision:2,changes:[key:.string(value)])
                #expect(!changed.accepts(grant,for:account))
                #expect(await changed.withdraw(grant,for:account,transport:transport) == "unconfirmed")
                await #expect(throws:ComponentAdapterError.denied) {
                    try await changed.exchange(.refresh("never"),account:account,registration:registration,transport:transport)
                }
            }
            #expect(!FileManager.default.fileExists(atPath:root.appending(path:"revoke").path))
            #expect(!FileManager.default.fileExists(atPath:root.appending(path:"count").path))
            let next = try await updated.exchange(.refresh(try #require(grant.refresh)),account:account,
                                                  registration:registration,transport:transport)
            #expect(updated.accepts(next,for:account))
            #expect(try String(contentsOf:root.appending(path:"identity"),encoding:.utf8) == "11")
            #expect(await updated.withdraw(next,for:account,transport:transport) == "accepted")
            #expect(try String(contentsOf:root.appending(path:"revoke"),encoding:.utf8) == "latest")
        }
    }

    @Test func rejectAmbiguousIdentityAndScope() async throws {
        try await fixture { root,transport in
            let f = Example()
            for mode in ["extra","omitted","no-refresh","no-access","duplicate","nested","echo"] {
                await #expect(throws:ComponentAdapterError.denied) {
                    try await f.authorize(root,transport,mode)
                }
                let revoke = root.appending(path:"revoke")
                #expect(try String(contentsOf:revoke,encoding:.utf8) == "old")
                try FileManager.default.removeItem(at:revoke)
            }
            #expect(try String(contentsOf:root.appending(path:"identity"),encoding:.utf8) == "111")
            await #expect(throws:ComponentAdapterError.invalid) {
                try await f.authorize(root,transport,"blank-refresh")
            }
            let cleanup = root.appending(path:"revoke")
            #expect(try String(contentsOf:cleanup,encoding:.utf8) == "old")
            try FileManager.default.removeItem(at:cleanup)
            await #expect(throws:ComponentAdapterError.unavailable) {
                try await f.authorize(root,transport,"offline")
            }
            #expect(try String(contentsOf:cleanup,encoding:.utf8) == "old")
            let first = try await f.authorize(root,transport,"normal")
            try Data("standard-foreign".utf8).write(to:root.appending(path:"scenario"))
            await #expect(throws:ComponentAdapterError.denied) {
                try await f.provider().exchange(.refresh(try #require(first.refresh)),account:f.account("trusted-user"),
                                                registration:#require(first.oauth),transport:transport)
            }
            #expect(try String(contentsOf:root.appending(path:"revoke"),encoding:.utf8) == "latest")
        }
    }

    @Test func exactIdentityFieldSpelling() async throws {
        try await fixture { root,transport in
            let f = Example()
            // U+212A compares equal to K as a Swift String but names a different JSON field.
            await #expect(throws:ComponentAdapterError.denied) {
                try await f.authorize(root,transport,"alias")
            }
            let grant = try await f.authorize(root,transport,"key")
            #expect(grant.oauth?.verifiedSubject == "trusted-user")
        }
    }

    @Test func changedAuthorityBeforeIdentity() async throws {
        try await fixture { root,transport in
            await #expect(throws:ComponentAdapterError.conflict) {
                try await Example().authorize(root,transport,"normal") {
                    if FileManager.default.fileExists(atPath:root.appending(path:"issued").path) {
                        throw ComponentAdapterError.conflict
                    }
                }
            }
            #expect(!FileManager.default.fileExists(atPath:root.appending(path:"identity").path))
            let result = try String(contentsOf:root.appending(path:"revoke"),encoding:.utf8)
            #expect(result == "old")
        }
    }

    @Test(arguments:["renamed","interrupted","withdrawn"])
    func signedWorkspaceRefresh(_ scenario: String) async throws {
        try await fixture { root,transport in
            let f = try await ComponentUpdateTests.Fixture()
            defer { f.dispose() }
            let signer = OAuthDeliveryTests.Signer()
            let service = f.service
            let store = service.store
            let workspace = try #require(await store.snapshot().workspaceID)
            let device = f.device.id
            let remote = PairedDevice(name:"Other")
            try await store.update { state in
                state.app.devices.append(remote)
                var profile = DeviceProfile(device,alias:"Host",enabled:false)
                profile.verifiedHost = true
                state.devices = DeviceBoard()
                state.devices?.host = device
                state.devices?.profiles = [profile]
            }
            let package = try await OAuthChannelTests.install(signer,service:service,device:device)
            let example = Example(workspace:workspace,installation:try #require(package.installation),owner:device)
            let account = try example.account("trusted-user")
            let vault = HostAccountVault(host:service.host)
            let coordinator = OAuthCoordinator(transport:transport)
            let grant = try await example.authorize(root,transport,scenario == "interrupted" ? "slow" : "normal")
            let state = await store.snapshot()
            let provider = try #require(await coordinator.profile(for:account,in:state))
            #expect(provider.accepts(grant,for:account))
            #expect(OAuthProvider.requiresStandard(entry:"alias",declaration:"alias",origin:"https://elsewhere.example",
                endpoint:"https://API.Example.Com.:8443/other",in:state))
            try await store.update { state in
                state.components.connections[account.id] = try CJ.encoding(account)
                try vault.stage(grant,for:account)
            }
            @Sendable func credential() async throws -> HostAccountSecret {
                try await coordinator.credential(account,host:service.host,store:store,check:{})
            }
            if scenario == "renamed" {
                try await store.acceptOAuthSnapshot(signer.document(2,fields:["name":.string("Updated")]),
                                                    keys:signer.keys,workspace:workspace)
                try await withThrowingTaskGroup(of:UUID.self) { group in
                    for _ in 0..<12 { group.addTask { try await credential().version } }
                    var versions = Set<UUID>()
                    for try await result in group { versions.insert(result) }
                    #expect(versions.count == 1 && !versions.contains(grant.version))
                }
                #expect(try String(contentsOf:root.appending(path:"count"),encoding:.utf8) == "1")
            } else {
                let pending = Task { if scenario == "interrupted" { _ = try await credential() } }
                if scenario == "interrupted" {
                    for _ in 0..<500 where !FileManager.default.fileExists(atPath:root.appending(path:"count").path) {
                        try await Task.sleep(for:.milliseconds(10))
                    }
                    #expect(try String(contentsOf:root.appending(path:"count"),encoding:.utf8) == "1")
                }
                try await store.acceptOAuthSnapshot(signer.document(2,fields:["status":.string("withdrawn")]),
                                                    keys:signer.keys,workspace:workspace)
                #expect(await coordinator.profile(for:account,in:await store.snapshot()) == nil)
                #expect(OAuthProvider.requiresStandard(entry:"demo",declaration:"demo",origin:account.origin,in:state))
                if scenario == "interrupted" {
                    await #expect(throws:(any Error).self) { try await pending.value }
                    #expect(try String(contentsOf:root.appending(path:"revoke"),encoding:.utf8) == "latest")
                    #expect(try String(contentsOf:root.appending(path:"identity"),encoding:.utf8) == "1")
                }
                try await store.acceptOAuthSnapshot(signer.document(3),keys:signer.keys,workspace:workspace)
                await #expect(throws:(any Error).self) { try await credential() }
                if scenario == "withdrawn" {
                    #expect(!FileManager.default.fileExists(atPath:root.appending(path:"count").path))
                }
            }
            let revision = await store.snapshot().contextRevision ?? 0
            let receipt = try await coordinator.disconnect(account,device:remote.id,service:service,revision:revision)
            #expect(receipt["local"] == .string("disconnected"))
            #expect(receipt["provider"] == .string(scenario == "renamed" ? "accepted" : "unconfirmed"))
            #expect(await store.snapshot().components.connections[account.id] == nil)
            #expect(throws:ComponentAdapterError.self) { try vault.read(account) }
            await #expect(throws:(any Error).self) { try await credential() }
        }
    }

    @Test func requireUnambiguousJSONEncoding() {
        func accepted(_ type: String) -> Bool {
            OAuthStandardService.isJSON(ServiceResponse(status:200,headers:["content-type":type],body:Data("{}".utf8)))
        }
        #expect(accepted("application/json"))
        #expect(accepted("Application/JSON; charset=UTF-8"))
        #expect(accepted(#"application/json; charset="utf-8""#))
        #expect(!accepted("application/json; charset=utf-16"))
        #expect(!accepted("application/json; charset=utf-8; charset=utf-16"))
        #expect(!accepted("application/json; profile=other"))
    }

    @Test func legacyGrantRequiresMatchingAuthority() throws {
        let params = try TaskBasis.fingerprint([String:String]())
        // Preserve the pre-snapshot registration format and fingerprint.
        let pin = try TaskBasis.fingerprint(["demo","https://api.example.com","demo","registered","sample",
            "https://origin.test/authorize","https://origin.test/token","","","true","read",params])
        let bytes = try JSONEncoder().encode(["client":"sample","profile":pin])
        let stored = try JSONDecoder().decode(OAuthRegistration.self,from:bytes)
        let secret = try HostAccountSecret(access:"synthetic",oauth:stored)
        let f = Example()
        let account = try f.account("existing-reader")
        func builtin(_ token: String) throws -> OAuthProvider {
            try OAuthProvider(id:"demo",origin:"https://api.example.com",declaration:"demo",
                authorize:"https://origin.test/authorize",token:token,client:.registered("sample"),
                scopes:["read"]) { $0.subject }
        }
        #expect(try builtin("https://origin.test/token").accepts(secret,for:account))
        #expect(try !builtin("https://origin.test/replaced").accepts(secret,for:account))
        #expect(try !f.provider().accepts(secret,for:account))
    }

    @Test func decodeLegacyVault() throws {
        let data = Data(#"{"client":"legacy","profile":"original"}"#.utf8)
        let old = try JSONDecoder().decode(OAuthRegistration.self,from:data)
        #expect(old.standard == nil && old.verifiedSubject == nil)
        #expect(try ComponentJSONDocument.decode(JSONEncoder().encode(old),path:"legacy") ==
                ComponentJSONDocument.decode(data,path:"legacy"))
    }
}
#endif
