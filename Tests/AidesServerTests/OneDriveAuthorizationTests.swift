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
            await #expect(throws:ComponentAdapterError.denied) {
                try await OAuthCoordinator.current.credential(drive,host:service.host,store:service.store,check:{})
            }
            let marker = x.peer.root.appending(path:"renewed-permission")
            #expect(try String(contentsOf:marker,encoding:.utf8) == "write")
            let state = await service.store.snapshot()
            #expect(state.accountState(drive.id) == .reauthorizationRequired)
            #expect(throws:ComponentAdapterError.self) { try x.f.vault.read(drive) }
            #expect(state.accountState(mail.id) == .active)
            #expect(try x.f.vault.read(mail).version == mailVersion)
            try x.peer.scenario("normal")
            let recovery = try await x.begin("onedrive",recovery:drive.id)
            let result = try await x.request("oauthPoll",recovery)
            #expect(result["connection"] == .id(drive.id))
            let current = await service.store.snapshot()
            let restored = try HostAccount.decode(#require(current.components.connections[drive.id]))
            #expect(restored.generation != drive.generation && restored.subject == drive.subject)
            #expect(restored.scopes == ["drive.read"])
            #expect(current.accounts.links[drive.id]?.account == current.accounts.links[mail.id]?.account)
            await #expect(throws:ComponentAdapterError.unavailable) {
                try await OAuthCoordinator.current.credential(drive,host:service.host,store:service.store,check:{})
            }
            #expect(try x.f.vault.read(mail).version == mailVersion)
        }
    }
    @Test func overlappingRootsWithOneReadOnlyAccountKeepDistinctSelections() async throws {
        let suite = OneDriveTests()
        try await suite.loopback { peer in
            let drive = try OneDriveOAuth.profile(OneDriveTests.client)
            let auth = OAuthCoordinator(providers:[drive],transport:peer.transport)
            try await OAuthCoordinator.$current.withValue(auth) {
                let fixture = try suite.fixture(OneDriveService.routes,component:"demoonedrive")
                let x = try await OAuthIdentityChoiceTests.Fixture(peer,drivePackage:fixture)
                let account = try await x.request("oauthPoll",x.begin("onedrive")).identifier("connection")
                let f = x.f
                try await f.service.store.update { state in
                    state.components.areaMembers?[f.area.id]?.append(x.drive.uuidString)
                }
                func bind(_ roots: String...) async throws -> ComponentBinding {
                    let fields: [String:CJ] = ["installation":.id(x.drive),"area":.id(f.area.id),
                        "kind":.string("connector"),"entry":.string("onedrive"),"connection":.id(account),
                        "resources":.array(roots.map(CJ.string)),"operations":.array([.string("browse")])]
                    _ = try await f.manage("bind",["binding":.object(fields)],as:f.remote.id)
                    let source = try #require(await f.service.store.snapshot().bindings?.last)
                    _ = try await f.manage("bind",["binding":.object(["installation":.id(x.drive),
                        "area":.id(f.area.id),"kind":.string("view"),"entry":.string("onedrive"),
                        "connector":.id(source.id)])],as:f.remote.id)
                    return try #require(await f.service.store.snapshot().bindings?.last)
                }
                let outer = try await bind("D/F"), inner = try await bind("D/S")
                let both = try await bind("D/F","D/S")
                let delivery = ComponentDelivery(testHostHandler:{
                    try await ServiceHost.execute($0,transport:peer.transport)
                })
                func browse(_ page: ComponentBinding, _ resource: String?, folder: String = "") async throws -> CJ {
                    var input: [String:CJ] = ["folder":.string(folder)]
                    input["resource"] = resource.map(CJ.string)
                    let result = try await f.service.invokePage(.object(["action":.string("invoke"),
                        "hostCapabilities":HostCapability.advertisement,"binding":.id(page.id),
                        "version":.int(page.version),"area":.id(page.area),"operation":.string("browse"),
                        "requestID":.id(UUID()),"presentationVersion":.int(4),"readOnly":.bool(true),
                        "input":.object(input)]),
                        device:f.remote.id,delivery:delivery)
                    return try #require(result["data"])
                }
                let a = try await browse(outer,"D/F",folder:"S")
                let b = try await browse(inner,"D/S")
                #expect(a["version"] != b["version"])
                let left = try #require(a["items"]?.list.first), right = try #require(b["items"]?.list.first)
                #expect(left["id"] == right["id"] && left["id"] == .string("N"))
                #expect(left["version"] != right["version"])
                let first = try await browse(both,"D/F",folder:"S")
                let second = try await browse(both,"D/S")
                #expect(first["resource"] == .string("D/F") && second["resource"] == .string("D/S"))
                #expect(first["version"] != second["version"])
                #expect(first["items"]?.list.first?["version"] != second["items"]?.list.first?["version"])
                let calls = peer.root.appending(path:"calls")
                let before = try Data(contentsOf:calls)
                await #expect(throws:(any Error).self) { try await browse(both,nil) }
                await #expect(throws:(any Error).self) { try await browse(both,"D/X") }
                await #expect(throws:(any Error).self) { try await browse(inner,"D/F") }
                await #expect(throws:(any Error).self) { try await browse(outer,"D/S") }
                #expect(try Data(contentsOf:calls) == before)
            }
        }
    }
}
#endif
