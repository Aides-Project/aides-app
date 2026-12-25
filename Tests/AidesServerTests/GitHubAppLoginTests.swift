#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GitHubAppLoginTests {
    static let registration = TrustedOAuth.Registration(
        review:.init(environment:.testing,service:.github,reference:"fixture",
                     checks:[.identity,.refresh,.deviceFlow,.installationSelection],scopes:["offline_access"]),
        clientID:"Iv1.exampleclient0001",github:.init(appID:42,slug:"example",owner:"example",name:"Example",
            permissions:["metadata":"read","pull_requests":"read","checks":"read"]))

    struct Context {
        let fixture: AccountFixture
        let peer: AccountProbeTests.Peer
        let gateway: OperationGateway
        let installation: UUID
        let workspace: UUID
        var store: StateStore<ServerState> { fixture.service.store }

        init(_ peer: AccountProbeTests.Peer, trusted: Bool) async throws {
            try peer.mode("app-ok")
            self.peer = peer
            fixture = try await AccountFixture(peer.root.appending(path:"workspace"))
            gateway = OperationGateway(registry:.init(workspace:fixture.service.host.directory))
            installation = try await GitHubAppTrustTests.install(fixture,trusted:trusted)
            workspace = try #require(await fixture.service.store.snapshot().workspaceID)
            try await fixture.service.store.update { state in
                for device in state.app.devices { state.tokenOwners[Host.digest(Host.token())] = device.id }
            }
        }

        func request(_ action: String, _ fields: [String:CJ], as device: UUID? = nil) async throws -> CJ {
            var payload = fields
            payload["action"] = .string(action)
            payload["workspaceID"] = .id(workspace)
            return try await gateway.manage(.object(payload),device:device ?? fixture.remote.id,service:fixture.service)
        }

        func profiles() async throws -> CJ {
            try await request("oauthProfiles",["installation":.id(installation),"entry":.string("repository")])
        }

        func begin(_ changes: [String:CJ] = [:]) async throws -> CJ {
            let result = try await profiles()
            let profile = try #require(result["profiles"]?.list.first { $0["id"] == .string("githubapp") })
            let fields: [String:CJ] = ["installation":.id(installation),"entry":.string("repository"),
                "revision":.int(await store.snapshot().contextRevision ?? 0),"hostCapabilities":HostCapability.advertisement,
                "origin":.string("https://api.github.com"),"declaration":.string("account"),"name":.string("Local name"),
                "method":.string("oauth"),"subject":.string("oauth"),"scopes":.array([.string("pulls.read")]),
                "deviceFlow":.bool(true),"semanticDigest":try #require(profile["semanticDigest"])]
            let response = try await request("oauthBegin",fields.merging(changes) { _,new in new })
            #expect(response["authorizationURL"] == .string(GitHubDeviceFlow.verificationURL))
            #expect(response["appID"] == .int(42))
            #expect(response["callbackPath"] == nil && response["deviceCode"] == nil)
            #expect(response["userCode"]?.text.count == 9)
            return try #require(response["flow"])
        }

        func poll(_ flow: CJ) async throws -> CJ {
            try await request("oauthPoll",["flow":flow])
        }

        func login() async throws -> HostAccount {
            let flow = try await begin()
            #expect(try await poll(flow)["pending"] == .bool(true))
            try await Task.sleep(for:.milliseconds(1100))
            let result = try await poll(flow)
            let id = try result.identifier("connection")
            #expect(result == .object(["connection":.id(id)]))
            #expect(try await poll(flow) == result)
            return try HostAccount.decode(#require(await store.snapshot().components.connections[id]))
        }

        func credential(_ account: HostAccount) async throws -> UUID {
            try await OAuthCoordinator.current.credential(account,host:fixture.service.host,store:store,check:{}).version
        }
    }

    private func isolated(trusted: Bool = true, _ run: (Context) async throws -> Void) async throws {
        try await AccountProbeTests().isolated { peer in
            try await GitHubAppOAuth.$reviewed.withValue(Self.registration) {
                let coordinator = OAuthCoordinator(transport:peer.transport)
                try await OAuthCoordinator.$current.withValue(coordinator) {
                    try await run(Context(peer,trusted:trusted))
                }
            }
        }
    }

    @Test func unreviewedOrUntrustedIsUnavailable() async throws {
        try await isolated(trusted:false) { x in
            let result = try await x.profiles()
            #expect(result["availability"] == .string("untrustedComponent"))
            #expect(x.peer.events.isEmpty)
        }
        try await isolated { x in
            try await OAuthCoordinator.$current.withValue(OAuthCoordinator(providers:[])) {
                let result = try await x.profiles()
                #expect(result["availability"] == .string("missingReview"))
            }
            let global = try await x.request("oauthProfiles",[:])
            #expect(global["profiles"]?.list.contains { $0["deviceFlow"] != nil } == false)
            for fields: [String:CJ] in [["port":.int(40400)],["deviceFlow":.bool(false)],["subject":.string("100")],
                ["semanticDigest":.string("other")],["scopes":.array([.string("pulls.write")])],
                ["userCode":.string("import")],["deviceCode":.string("import")]] {
                await #expect(throws:(any Error).self) { try await x.begin(fields) }
            }
            #expect(x.peer.events.isEmpty)
        }
    }

    @Test func consentChangesPreserveIdentityButNotTheGrant() throws {
        let current = try GitHubAppOAuth.Client(Self.registration)
        var changed = Self.registration
        changed.github = .init(appID:42,slug:"example",owner:"example",name:"Example",
                               permissions:["metadata":"read","pull_requests":"write","checks":"read"])
        let next = try GitHubAppOAuth.Client(changed)
        #expect(next.identityDomain == current.identityDomain && next.digest != current.digest)
        #expect(next.permissions.contains("pulls.write") && !current.permissions.contains("pulls.write"))
        changed.github = .init(appID:43,slug:"example",owner:"example",name:"Example",
                               permissions:["metadata":"read","pull_requests":"write","checks":"read"])
        #expect(try GitHubAppOAuth.Client(changed).identityDomain != current.identityDomain)
        var metadata = OAuthRegistration(client:"test",profile:"test",standard:nil)
        metadata.refreshExpiresAt = Int(Date.now.timeIntervalSince1970) - 1
        let expired = try HostAccountSecret(access:"fixture",refresh:"another",oauth:metadata)
        #expect(expired.refreshExpired && AccountHost.status(expired) == "expired")
    }

    @Test func initiatingPairOnlyAndNoCodeImport() async throws {
        try await isolated { x in
            let first = try await x.begin()
            let second = try await x.begin()
            #expect(first != second)
            for action in ["oauthPoll","oauthCancel"] {
                await #expect(throws:(any Error).self) {
                    try await x.request(action,["flow":first],as:x.fixture.owner.id)
                }
            }
            await #expect(throws:(any Error).self) {
                try await x.request("oauthPoll",["flow":first,"response":.string("import")])
            }
            _ = try await x.request("oauthCancel",["flow":first])
            await #expect(throws:(any Error).self) { try await x.poll(first) }
            await OAuthCoordinator.$current.withValue(OAuthCoordinator(providers:[])) {
                await #expect(throws:(any Error).self) { try await x.poll(second) }
            }
            try await x.store.update { $0.tokenOwners[Host.digest(Host.token())] = x.fixture.remote.id }
            await #expect(throws:(any Error).self) { try await x.poll(second) }
            let third = try await x.begin()
            try await x.store.update { $0.installed?[x.installation.uuidString]?.generation = UUID() }
            await #expect(throws:(any Error).self) { try await x.poll(third) }
            #expect(!x.peer.events.contains("redeem"))
        }
    }

    @Test func loginRefreshProbeAndDisconnect() async throws {
        try await isolated { x in
            let account = try await x.login()
            let old = try x.fixture.vault.read(account)
            #expect(account.subject == "100" && account.authorizedBy == x.fixture.remote.id && account.owner == x.fixture.owner.id)
            let linked = try #require(await x.store.snapshot().accounts.links[account.id])
            let profile = try await x.profiles()["profiles"]?.list.first { $0["deviceFlow"] == .bool(true) }
            #expect(profile?["identities"]?.list.first?["id"] == .id(linked.account))
            let serialized = try JSONEncoder().encode(await x.store.snapshot())
            for value in [old.access,old.refresh ?? "","TEST-ONLY",String(repeating:"a",count:40)] {
                #expect(serialized.range(of:Data(value.utf8)) == nil)
            }
            async let a = x.credential(account)
            async let b = x.credential(account)
            let (one,two) = try await (a,b)
            #expect(one == two && one != old.version)
            let fresh = try x.fixture.vault.read(account)
            #expect(fresh.version == one && fresh.oauth?.refreshExpiresAt != nil)
            #expect(fresh.access != old.access && fresh.refresh != old.refresh)
            #expect(x.peer.events.filter { $0 == "rotate" }.count == 1)
            let request: [String:CJ] = ["connection":.id(account.id),"workspaceID":.id(x.workspace)]
            #expect(try await x.fixture.manage("probeAccount",request)["status"] == .string("verified"))
            try x.peer.mode("app-wrong")
            #expect(try await x.fixture.manage("probeAccount",request)["status"] == .string("rejected"))
            let reply = try await x.fixture.manage("disconnect",request)
            #expect(reply["local"] == .string("disconnected") && reply["provider"] == .string("unsupported"))
            #expect(throws:(any Error).self) { try x.fixture.vault.read(account) }
            await #expect(throws:(any Error).self) { try await x.credential(account) }
        }
    }

    @Test(arguments:["app-wrong","app-repeat","app-redeny"])
    func rejectChangedActorOrFailedRotation(_ mode: String) async throws {
        try await isolated { x in
            let account = try await x.login()
            try x.peer.mode(mode)
            await #expect(throws:(any Error).self) { try await x.credential(account) }
            #expect(await x.store.snapshot().accountState(account.id) == .reauthorizationRequired)
            await #expect(throws:(any Error).self) { try await x.credential(account) }
            #expect(x.peer.events.filter { $0 == "rotate" }.count == 1)
        }
    }

    @Test func pauseSwitchAndReauthorizePreserveOwnership() async throws {
        try await isolated { x in
            let account = try await x.login()
            let identity = try #require(await x.store.snapshot().accounts.links[account.id]?.account)
            let renewal: [String:CJ] = ["reauthorizeConnection":.id(account.id)]
            let obsolete = try await x.begin(renewal)
            for paused in [true,false] {
                _ = try await x.fixture.manage("pauseAccount",["account":.id(identity),"workspaceID":.id(x.workspace),
                    "paused":.bool(paused),"connection":.id(account.id)])
                if paused { await #expect(throws:(any Error).self) { try await x.credential(account) } }
            }
            await #expect(throws:(any Error).self) { try await x.poll(obsolete) }
            let mismatched = try await x.begin(["identity":.id(identity)])
            try x.peer.mode("app-wrong")
            try await Task.sleep(for:.milliseconds(1100))
            #expect(try await x.poll(mismatched)["identityMismatch"] == .bool(true))
            #expect(await x.store.snapshot().components.connections.count == 1)
            try x.peer.mode("app-ok")
            let previous = try await x.begin(renewal)
            let next = try await x.begin(renewal)
            await #expect(throws:(any Error).self) { try await x.poll(previous) }
            try await Task.sleep(for:.milliseconds(1100))
            #expect(try await x.poll(next)["connection"]?.uuid == account.id)
            let current = await x.store.snapshot()
            #expect(current.accounts.links[account.id]?.account == identity)
            #expect(current.components.connections[account.id]?["generation"]?.uuid != account.generation)
            #expect(throws:(any Error).self) { try x.fixture.vault.read(account) }
        }
    }

    @Test func disconnectFencesLateRotation() async throws {
        try await isolated { x in
            let account = try await x.login()
            try x.peer.mode("app-refresh-gate")
            let task = Task { try await x.credential(account) }
            try await x.peer.wait { x.peer.events.contains("rotate") }
            let disconnect = Task { try await x.fixture.manage("disconnect",["connection":.id(account.id)]) }
            for _ in 0..<300 where await x.store.snapshot().components.connections[account.id] != nil {
                try await Task.sleep(for:.milliseconds(10))
            }
            #expect(await x.store.snapshot().components.connections[account.id] == nil)
            try Data().write(to:x.peer.root.appending(path:"resume"))
            await #expect(throws:(any Error).self) { try await task.value }
            let result = try await disconnect.value
            #expect(result["local"] == .string("disconnected") && result["provider"] != .string("accepted"))
            #expect(throws:(any Error).self) { try x.fixture.vault.read(account) }
        }
    }

    @Test func cancellationDuringActorVerification() async throws {
        try await isolated { x in
            let flow = try await x.begin()
            try x.peer.mode("app-user-gate")
            try await Task.sleep(for:.milliseconds(1100))
            let result = Task { try await x.poll(flow) }
            try await x.peer.wait { x.peer.events.contains("actor") }
            _ = try await x.request("oauthCancel",["flow":flow])
            try Data().write(to:x.peer.root.appending(path:"resume"))
            let reply = try? await result.value
            #expect(reply?["connection"] == nil)
            #expect(await x.store.snapshot().components.connections.isEmpty)
        }
    }
}
#endif
