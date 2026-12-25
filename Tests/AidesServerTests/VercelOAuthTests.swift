#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct VercelOAuthTests {
    static var registration: TrustedOAuth.Registration {
        .init(review:.init(environment:.testing, service:.vercel, reference:"vercel.testing.1",
              checks:[.publicClient,.identity,.refresh,.revocation,.distribution,.loopbackPKCE,.scopeMapping,.apiPermissions],
              scopes:["openid","offline_access"]), clientID:"cl_" + String(repeating:"a",count:32),
              remoteScopes:["project.read":["Team:Read Only","Projects:Read Only"],"domains.read":["Domains:Read Only"]])
    }

    @Test func separatePermissionsAndOnlyReviewedInteractiveReads() throws {
        var invalid = Self.registration
        invalid.remoteScopes["domains.read"] = ["Domains:Read and Write"]
        #expect(throws:ComponentAdapterError.invalid) { try VercelOAuth.profile(invalid) }
        try VercelOAuth.$reviewed.withValue(Self.registration) {
            let profile = try #require(OAuthProvider.installed.first { $0.id == "vercel" })
            #expect(profile.scopes == ["project.read","domains.read"])
            #expect(profile.verifiesIdentity)
            #expect(VercelService.routes.map(\.operation) == ["project","domains"])
            #expect(VercelService.routes.allSatisfy { $0.methods == ["oauth"] && $0.callers == ["view"] })
        }
        #expect(VercelService.installed == nil)
        #expect(!VercelOAuth.permits(["domains.read"]))
        #expect(!VercelOAuth.permits(["project.read","events.read"]))
    }

    struct Client {
        let fixture: VercelFixture
        let installation: UUID
        let workspace: UUID

        func call(_ action: String, _ extra: [String:CJ], owner: Bool = false) async throws -> CJ {
            var fields = extra
            fields["action"] = .string(action)
            fields["workspaceID"] = .id(workspace)
            return try await OperationGateway(registry:fixture.registry).manage(
                .object(fields), device:owner ? fixture.owner.id : fixture.remote.id, service:fixture.service)
        }

        func discover() async throws -> CJ {
            try await call("oauthProfiles",["installation":.id(installation),"entry":.string("vercel")])
        }

        func begin(subject: String = "oauth", scopes: [String] = ["project.read","domains.read"]) async throws -> [String:CJ] {
            let fields: [String:CJ] = [
                "installation":.id(installation),"entry":.string("vercel"),"declaration":.string("vercel"),
                "origin":.string(VercelService.origin),"name":.string("Synthetic"),"method":.string("oauth"),
                "hostCapabilities":HostCapability.advertisement,"subject":.string(subject),
                "scopes":.array(scopes.map(CJ.string)),"port":.int(50123),
                "revision":.int(await fixture.service.store.snapshot().contextRevision ?? 0)]
            let result = try await call("oauthBegin",fields)
            let url = try #require(URLComponents(string:result.field("authorization")))
            let params = Dictionary(uniqueKeysWithValues:(url.queryItems ?? []).map { ($0.name,$0.value ?? "") })
            #expect(url.host == "vercel.com" && url.path == "/oauth/authorize")
            #expect(params["scope"] == "offline_access openid")
            #expect(params["redirect_uri"] == "http://127.0.0.1:50123/oauth/vercel")
            #expect(params["code_challenge_method"] == "S256")
            #expect(params["client_secret"] == nil && params["code_verifier"] == nil)
            let response = "/oauth/vercel?state=" + (try #require(params["state"])) + "&code=approved"
            return ["response":.string(response),"flow":try #require(result["flow"])]
        }

        func connect(scopes: [String] = ["project.read","domains.read"]) async throws -> HostAccount {
            let poll = try await begin(scopes:scopes)
            await #expect(throws:ComponentAdapterError.denied) { try await call("oauthPoll",poll,owner:true) }
            let id = try await call("oauthPoll",poll).identifier("connection")
            await #expect(throws:ComponentAdapterError.denied) { try await call("oauthPoll",poll) }
            let state = await fixture.service.store.snapshot()
            return try HostAccount.decode(#require(state.components.connections[id]))
        }

        func credential(_ account: HostAccount) async throws -> HostAccountSecret {
            try await OAuthCoordinator.current.credential(account,host:fixture.host,store:fixture.service.store,check:{})
        }
    }

    func run(official: Bool = true, reviewed: Bool = true, _ body: (Client) async throws -> Void) async throws {
        try await VercelTests().fixture { fixture in
            let install = try await fixture.installFixture(official:official)
            let workspace = try #require(await fixture.service.store.snapshot().workspaceID)
            try await VercelOAuth.$reviewed.withValue(reviewed ? Self.registration : nil) {
                let coordinator = OAuthCoordinator(transport:fixture.transport)
                try await OAuthCoordinator.$current.withValue(coordinator) {
                    try await body(Client(fixture:fixture,installation:install,workspace:workspace))
                }
            }
        }
    }

    @Test(arguments:[true,false])
    func noLoginWithoutReviewOrCatalogEntry(_ official: Bool) async throws {
        try await run(official:official,reviewed:!official) { client in
            let profile = try await client.discover()
            #expect(profile["availability"] == .string(official ? "missingReview" : "untrustedComponent"))
            #expect(profile["profiles"]?.list.contains { $0["id"] == .string("vercel") } == false)
            await #expect(throws:ComponentAdapterError.denied) { try await client.begin() }
            #expect(try client.fixture.calls().isEmpty)
        }
    }

    @Test func noUnverifiedGrant() async throws {
        try await run { client in
            await #expect(throws:ComponentAdapterError.denied) { try await client.begin(subject:"userABC") }
            await #expect(throws:ComponentAdapterError.denied) { try await client.begin(scopes:["project.read","events.read"]) }
            #expect(try client.fixture.calls().isEmpty)
            for mode in ["scope","missing","noRefresh","client","issuer","inactive","stale","duplicateScope","reduced"] {
                try client.fixture.mode(mode)
                let poll = try await client.begin()
                await #expect(throws:ComponentAdapterError.unavailable) { try await client.call("oauthPoll",poll) }
                #expect(await client.fixture.service.store.snapshot().components.connections.isEmpty)
                #expect(try client.fixture.calls().last == "POST /login/oauth/token/revoke")
            }
        }
    }

    @Test(arguments:[true,false])
    func pairedLoginSingleFlightAndDisconnect(_ accepted: Bool) async throws {
        try await run { client in
            let f = client.fixture
            let unscoped = try await client.call("oauthProfiles",[:])
            #expect(unscoped["profiles"]?.list.contains { $0["id"] == .string("vercel") } == false)
            await #expect(throws:ComponentAdapterError.denied) {
                try await client.call("oauthProfiles",["installation":.id(UUID()),"entry":.string("vercel")])
            }
            #expect(try await client.discover()["availability"] == .string("available"))
            let account = try await client.connect()
            #expect(account.subject == "userABC" && account.authorizedBy == f.remote.id && account.owner == f.owner.id)
            async let a = client.credential(account)
            async let b = client.credential(account)
            let (first,second) = try await (a,b)
            #expect(first.version == second.version && first.oauth?.verifiedSubject == account.subject)
            #expect(try f.calls().filter { $0 == "POST /login/oauth/token" }.count == 2)
            let state = await f.service.store.snapshot()
            let serialized = String(decoding:try JSONEncoder().encode(state),as:UTF8.self)
            #expect(!serialized.contains("synthetic-next") && !serialized.contains("rotation-first"))
            if !accepted { try f.mode("noRevoke") }
            let result = try await OAuthCoordinator.current.disconnect(account,device:f.owner.id,
                service:f.service,revision:state.contextRevision ?? 0)
            #expect(result["local"] == .string("disconnected"))
            #expect(result["provider"] == .string(accepted ? "accepted" : "unconfirmed"))
            #expect(throws:(any Error).self) { try HostAccountVault(host:f.host).read(account) }
            await #expect(throws:(any Error).self) { try await client.credential(account) }
        }
    }

    @Test(arguments:["changed","repeat","scope","reduced"])
    func rotationCannotChangeUserOrScopes(_ mode: String) async throws {
        try await run { client in
            let account = try await client.connect()
            try client.fixture.mode(mode)
            await #expect(throws:ComponentAdapterError.denied) { try await client.credential(account) }
            let calls = try client.fixture.calls()
            #expect(calls.last == "POST /login/oauth/token/revoke")
            #expect(await client.fixture.service.store.snapshot().accountState(account.id) != .active)
            await #expect(throws:(any Error).self) { try await client.credential(account) }
            #expect(try client.fixture.calls() == calls)
        }
    }
}
#endif
