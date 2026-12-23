#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct OAuthIdentityChoiceTests {
    struct Fixture {
        let peer: OneDriveTests.Peer
        let f: AccountFixture
        let mail,drive: UUID
        let workspace: UUID
        let gateway: OperationGateway

        init(_ peer: OneDriveTests.Peer, drivePackage: LocalImport? = nil) async throws {
            self.peer = peer
            let f = try await AccountFixture(peer.root.appending(path:"host"))
            self.f = f
            let registry = ComponentRegistry(workspace:f.service.host.directory)
            gateway = OperationGateway(registry:registry)
            workspace = try #require(await f.service.store.snapshot().workspaceID)
            func install(_ entry: String) async throws -> UUID {
                let manifest = #"""
                {"id":"demo\#(entry)","name":"Same label","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
                 "connectors":[{"id":"\#(entry)","name":"Service","entry":"connector/service.json"}]}
                """#
                let connector = #"""
                {"connections":[{"id":"\#(entry)","origin":"https://graph.microsoft.com"}],
                 "operations":[{"id":"status","name":"Status","effects":["read"],"availability":["view"],
                  "connection":"\#(entry)","input":{"type":"object"},"output":{"type":"object"},
                  "execution":{"adapter":"host","capability":"account","action":"status","version":1}}]}
                """#
                let template = LocalImport(source:entry,files:["component.json":Data(manifest.utf8),
                    "connector/service.json":Data(connector.utf8)])
                let archive = entry == "onedrive" ? drivePackage ?? template : template
                return try await f.service.store.update { state in
                    try registry.install(archive,state:&state)
                    return try #require(state.installed?.values.first { $0.manifest.id == "demo" + entry }?.installation)
                }
            }
            mail = try await install("outlook")
            drive = try await install("onedrive")
        }

        func request(_ action: String, _ fields: [String:CJ] = [:], local: Bool = false) async throws -> CJ {
            var p = fields
            p["action"] = .string(action)
            p["workspaceID"] = .id(workspace)
            return try await gateway.manage(.object(p),device:local ? f.owner.id : f.remote.id,service:f.service)
        }

        func options() async throws -> [CJ] {
            let catalog = try await request("oauthProfiles",["installation":.id(drive),"entry":.string("onedrive")])
            let profile = try #require(catalog["profiles"]?.list.first { $0["id"] == .string("onedrive") })
            return try #require(profile["identities"]?.arrayValue)
        }

        func begin(_ entry: String, identity: UUID? = nil, recovery: UUID? = nil, subject: String = "oauth",
                   local: Bool = false, write: Bool = false) async throws -> [String:CJ] {
            let mail = entry == "outlook"
            var p: [String:CJ] = [
                "revision":.int(await f.service.store.snapshot().contextRevision ?? 0),
                "hostCapabilities":HostCapability.advertisement,"installation":.id(mail ? self.mail : drive),
                "entry":.string(entry),"origin":.string(OutlookOAuth.origin),"declaration":.string(entry),
                "name":.string("Same label"),"method":.string("oauth"),"subject":.string(subject),
                "scopes":.array(write ? [.string("drive.read"),.string("drive.write")] : [.string(mail ? "mail.list" : "drive.read")]),
                "port":.int(51001)
            ]
            p["identity"] = identity.map(CJ.id)
            p["reauthorizeConnection"] = recovery.map(CJ.id)
            let response = try await request("oauthBegin",p,local:local)
            let url = try response.field("authorization")
            let items = try #require(URLComponents(string:url)?.queryItems)
            let state = try #require(items.first { $0.name == "state" }?.value)
            let scopes = try #require(items.first { $0.name == "scope" }?.value)
            #expect(scopes.contains(mail ? "Mail.ReadBasic" : "Files.Read"))
            #expect(!scopes.contains(mail ? "Files.Read" : "Mail.ReadBasic"))
            if let identity { #expect(!url.contains(identity.uuidString)) }
            return ["flow":try #require(response["flow"]),
                    "response":.string("/oauth/" + entry + "?state=" + state + "&code=approved")]
        }
    }

    private func fixture(_ body: (Fixture) async throws -> Void) async throws {
        try await OneDriveTests().loopback { peer in
            let mail = try OutlookOAuth.profile(UUID(uuidString:"33333333-3333-4333-8333-333333333333"))
            let drive = try OneDriveOAuth.profile(OneDriveTests.client)
            let host = OAuthCoordinator(providers:[drive,mail],transport:peer.transport)
            try await OAuthCoordinator.$current.withValue(host) { try await body(Fixture(peer)) }
        }
    }

    @Test func pairedSignInCreatesASeparateGrantUnderTheSelectedIdentity() async throws {
        try await fixture { x in
            #expect(try await x.options().isEmpty)
            let first = try await x.request("oauthPoll",x.begin("outlook",local:true),local:true)
            let mail = try first.identifier("connection")
            let before = await x.f.service.store.snapshot()
            let school = try #require(before.accounts.links[mail]?.account)
            let options = try await x.options()
            #expect(options == [.object(["id":.id(school),"name":.string("Same label")])])
            let unscoped = try await x.request("oauthProfiles")
            #expect(unscoped["profiles"]?.list.contains { $0["identities"] != nil } == false)
            let second = try await x.request("oauthPoll",x.begin("onedrive",identity:school))
            let drive = try second.identifier("connection")
            let after = await x.f.service.store.snapshot()
            #expect(after.accounts.links[drive]?.account == school && mail != drive)
            #expect(after.components.connections[mail] == before.components.connections[mail])
            let firstAccount = try HostAccount.decode(#require(after.components.connections[mail]))
            let next = try HostAccount.decode(#require(after.components.connections[drive]))
            #expect(firstAccount.subject == next.subject && next.subject == OneDriveTests.subject)
            #expect(firstAccount.generation != next.generation && firstAccount.installation != next.installation)
            #expect(next.scopes == ["drive.read"] && firstAccount.scopes == ["mail.list"])
            #expect(next.authorizedBy == x.f.remote.id && firstAccount.authorizedBy == x.f.owner.id)
            let a = try x.f.vault.read(firstAccount), b = try x.f.vault.read(next)
            #expect(a.access != b.access && a.refresh != b.refresh && a.oauth?.client != b.oauth?.client)
            #expect(try !OneDriveOAuth.profile(OneDriveTests.client).accepts(a,for:next))
            #expect(after.components.settings == before.components.settings)
            #expect(after.accounts.identities.count == 1)
        }
    }

    @Test func aBrowserCanNeverReplaceTheSelectedAccount() async throws {
        try await fixture { x in
            let first = try await x.request("oauthPoll",x.begin("outlook"))
            let id = try first.identifier("connection")
            let before = await x.f.service.store.snapshot()
            let school = try #require(before.accounts.links[id]?.account)
            await #expect(throws:(any Error).self) { try await x.begin("onedrive",identity:UUID()) }
            await #expect(throws:(any Error).self) {
                try await x.begin("onedrive",identity:school,subject:OneDriveTests.subject)
            }
            for scenario in ["account","personal"] {
                try x.peer.scenario(scenario)
                let reply = try await x.request("oauthPoll",x.begin("onedrive",identity:school))
                #expect(reply == .object(["denied":.bool(true),"identityMismatch":.bool(true)]))
                #expect(await x.f.service.store.snapshot().components.connections == before.components.connections)
            }
            for scenario in ["objectMismatch","audienceMismatch","issuerMismatch","extra"] {
                try x.peer.scenario(scenario)
                await #expect(throws:(any Error).self) {
                    try await x.request("oauthPoll",x.begin("onedrive",identity:school))
                }
                #expect(await x.f.service.store.snapshot().accounts == before.accounts)
            }
            try x.peer.scenario("personal")
            let other = try await x.request("oauthPoll",x.begin("onedrive"))
            let personal = try other.identifier("connection")
            let current = await x.f.service.store.snapshot()
            #expect(current.accounts.links[personal]?.account != school)
            #expect(try await x.options().count == 2)
            #expect(current.components.connections[id] == before.components.connections[id])
        }
    }

    @Test func latestRecoverySupersedesTheEarlierBrowserWithoutCrossingDevices() async throws {
        try await fixture { x in
            let initial = try await x.begin("outlook")
            let first = try await x.request("oauthPoll",initial)
            let receipt = ["flow":try #require(initial["flow"])]
            #expect(try await x.request("oauthPoll",receipt) == first)
            let id = try first.identifier("connection")
            let state = await x.f.service.store.snapshot()
            let school = try #require(state.accounts.links[id]?.account)
            await #expect(throws:(any Error).self) { try await x.begin("outlook",identity:school,recovery:id) }
            let old = try await x.begin("outlook",recovery:id)
            let fresh = try await x.begin("outlook",recovery:id,local:true)
            await #expect(throws:(any Error).self) { try await x.request("oauthPoll",old) }
            await #expect(throws:(any Error).self) { try await x.request("oauthPoll",fresh) }
            #expect(await x.f.service.store.snapshot().components.connections == state.components.connections)
            let result = try await x.request("oauthPoll",fresh,local:true)
            #expect(result["connection"] == .id(id))
            await #expect(throws:(any Error).self) { try await x.request("oauthPoll",receipt) }
            let updated = await x.f.service.store.snapshot()
            #expect(updated.accounts.links[id]?.account == school)
            #expect(updated.components.connections[id]?["generation"] != state.components.connections[id]?["generation"])
        }
    }

    @Test func managedPauseRetiresLoginAndRecoveryWithoutReplayingAfterResume() async throws {
        try await fixture { x in
            let initial = try await x.request("oauthPoll",x.begin("outlook"))
            let mail = try initial.identifier("connection")
            let before = await x.f.service.store.snapshot()
            let school = try #require(before.accounts.links[mail]?.account)
            let attempt = try await x.begin("onedrive",identity:school)
            let recovery = try await x.begin("outlook",recovery:mail,local:true)
            let action: [String:CJ] = ["workspaceID":.id(x.workspace), "account":.id(school)]
            _ = try await x.f.manage("pauseAccount",action.merging(["paused":.bool(true)]) { _,new in new },as:x.f.remote.id)
            #expect(try await x.options().isEmpty)
            await #expect(throws:(any Error).self) { try await x.begin("onedrive",identity:school) }
            _ = try await x.f.manage("pauseAccount",action.merging(["paused":.bool(false)]) { _,new in new })
            await #expect(throws:(any Error).self) { try await x.request("oauthPoll",attempt) }
            await #expect(throws:(any Error).self) { try await x.request("oauthPoll",recovery,local:true) }
            let resumed = await x.f.service.store.snapshot()
            #expect(resumed.components.connections == before.components.connections)
            #expect(resumed.accountState(mail) == .active)
            let fresh = try await x.request("oauthPoll",x.begin("onedrive",identity:school))
            let drive = try fresh.identifier("connection")
            #expect(await x.f.service.store.snapshot().accounts.links[drive]?.account == school)
        }
    }

    @Test func oldClientsNeverMergeByNameOrBypassAnAccountPause() async throws {
        try await fixture { x in
            _ = try await x.f.connect(["name":.string("Same label"),"subject":.string(OneDriveTests.subject)])
            #expect(try await x.options().isEmpty)
            let old = try await x.request("oauthPoll",x.begin("outlook",subject:OneDriveTests.subject))
            let id = try old.identifier("connection")
            let state = await x.f.service.store.snapshot()
            let school = try #require(state.accounts.links[id]?.account)
            #expect(state.accounts.identities.count == 2)
            try await x.f.service.store.update { $0.accounts.identities[school]?.proof = nil }
            try await OAuthCoordinator.current.backfillIdentities(store:x.f.service.store,host:x.f.service.host)
            let migrated = await x.f.service.store.snapshot()
            #expect(migrated.accounts.identities[school]?.proof == state.accounts.identities[school]?.proof)
            let attempt = try await x.begin("onedrive",identity:school)
            try await x.f.service.store.update { state in
                state.accounts.identities[school]?.paused = true
                state.accounts.identities[school]?.generation = UUID()
            }
            #expect(try await x.options().isEmpty)
            await #expect(throws:(any Error).self) {
                try await x.request("oauthPoll",x.begin("onedrive",subject:OneDriveTests.subject))
            }
            try await x.f.service.store.update { state in
                state.accounts.identities[school]?.paused = false
                state.accounts.identities[school]?.generation = UUID()
            }
            await #expect(throws:(any Error).self) { try await x.request("oauthPoll",attempt) }
            #expect(await x.f.service.store.snapshot().components.connections == state.components.connections)
        }
    }
}
#endif
