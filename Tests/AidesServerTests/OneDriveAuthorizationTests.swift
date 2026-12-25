#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct OneDriveAuthorizationTests {
    @Test func delegatedScopeCeiling() throws {
        if TrustedOAuth.buildEnvironment == nil {
            #expect(OneDriveOAuth.reviewed == nil)
            #expect(!OAuthProvider.installed.contains { $0.id == "onedrive" })
        }
        let base: Set<String> = ["openid","offline_access","User.Read"]
        let read = base.union(["Files.Read"])
        let write = base.union(["Files.ReadWrite"])
        let review = TrustedOAuth.Review(environment:.testing,service:.onedrive,
            reference:"onedrive.testing.1",checks:[.publicClient,.identity,.refresh,.revocation,
                                                 .distribution,.loopbackPKCE,.delegated],scopes:read)
        let client = OneDriveTests.client.uuidString.lowercased()
        let row = TrustedOAuth.Registration(review:review,clientID:client)
        let entry = TrustedOAuth.Entry(service:.onedrive,registration:row)
        let catalog = TrustedOAuth.Catalog(testing:[entry],production:[])
        let test = try #require(catalog.registration(.onedrive,in:.testing))
        #expect(catalog.registration(.outlook,in:.testing) == nil)
        #expect(catalog.registration(.onedrive,in:.production) == nil)
        #expect(test.permits(client:client,requested:read))
        #expect(!test.permits(client:client,requested:write))
        #expect(!test.permits(client:client,requested:base.union(["Files.Read.All"])))
        let flags = OneDriveOAuth.permissions.sorted()
        for mask in 0..<(1 << flags.count) {
            let local = Set(flags.indices.compactMap { mask & (1 << $0) == 0 ? nil : flags[$0] })
            let writing = local.contains("drive.write")
            if !local.contains("drive.read") || (!writing && local.contains("drive.upload")) {
                #expect(throws:ComponentAdapterError.denied) { try OneDriveOAuth.requested(local) }
            } else {
                #expect(try OneDriveOAuth.requested(local) == (writing ? write : read))
            }
        }
    }

    private func linked(_ body: (OAuthIdentityChoiceTests.Fixture,HostAccount,HostAccount) async throws -> Void) async throws {
        try await OneDriveTests().loopback { peer in
            let mail = try OutlookOAuth.profile(UUID(uuidString:"33333333-3333-4333-8333-333333333333"))
            let drive = try OneDriveOAuth.profile(OneDriveTests.client)
            let auth = OAuthCoordinator(providers:[mail,drive],transport:peer.transport)
            try await OAuthCoordinator.$current.withValue(auth) {
                let x = try await OAuthIdentityChoiceTests.Fixture(peer)
                let inbox = try await x.request("oauthPoll",x.begin("outlook",local:true),local:true)
                let mailID = try inbox.identifier("connection")
                let identity = try #require(await x.f.service.store.snapshot().accounts.links[mailID]?.account)
                try peer.scenario("workspace")
                let files = try await x.request("oauthPoll",x.begin("onedrive",identity:identity,write:true))
                let driveID = try files.identifier("connection")
                let state = await x.f.service.store.snapshot()
                #expect(state.accounts.links[driveID]?.account == identity)
                let first = try HostAccount.decode(#require(state.components.connections[mailID]))
                let second = try HostAccount.decode(#require(state.components.connections[driveID]))
                #expect(first.subject == second.subject && second.subject == OneDriveTests.subject)
                #expect(first.authorizedBy == x.f.owner.id && second.authorizedBy == x.f.remote.id)
                try await body(x,first,second)
            }
        }
    }

    @Test(arguments:["onedrive","outlook"])
    func disconnectOnlySelectedGrant(entry: String) async throws {
        try await linked { x,mail,drive in
            let (remove,keep) = entry == "onedrive" ? (drive,mail) : (mail,drive)
            let before = try x.f.vault.read(keep)
            let answer = try await x.f.manage("disconnect",["connection":.id(remove.id)],
                                              as:entry == "onedrive" ? x.f.owner.id : x.f.remote.id)
            #expect(answer == .object(["local":.string("disconnected"),"provider":.string("unsupported")]))
            #expect(throws:ComponentAdapterError.self) { try x.f.vault.read(remove) }
            let reopened = try await AidesService(host:x.f.service.host)
            let state = await reopened.store.snapshot()
            #expect(state.components.connections[remove.id] == nil)
            #expect(state.accountState(keep.id) == .active)
            let active = try await OAuthCoordinator.current.credential(keep,host:reopened.host,store:reopened.store,check:{})
            #expect(active.version == before.version)
        }
    }

    @Test(arguments:["normal","tenantdeny"])
    func lostWriteGrantDuringRefreshRequiresNewConsent(scenario: String) async throws {
        try await linked { x,mail,drive in
            let service = x.f.service
            let old = try x.f.vault.read(drive)
            let mailVersion = try x.f.vault.read(mail).version
            let due = try HostAccountSecret(access:old.access,refresh:old.refresh,
                                            expiresAt:Int(Date.now.timeIntervalSince1970) + 30,oauth:old.oauth)
            try await x.f.vault.replace(due,for:drive,expected:old.version,store:service.store)
            // The normal fixture issues only Files.Read. Never silently downgrade
            // a write binding or let a failed renewal affect the Outlook grant.
            try x.peer.scenario(scenario)
            await #expect(throws:ComponentAdapterError.unavailable) {
                try await OAuthCoordinator.current.credential(drive,host:service.host,store:service.store,check:{})
            }
            let state = await service.store.snapshot()
            #expect(state.accountState(drive.id) == .reauthorizationRequired)
            #expect(throws:ComponentAdapterError.self) { try x.f.vault.read(drive) }
            #expect(state.accountState(mail.id) == .active)
            #expect(try x.f.vault.read(mail).version == mailVersion)
        }
    }
}
#endif
