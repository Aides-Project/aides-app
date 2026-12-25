#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// One continuous host transaction history. Use actual provider identity checks,
/// credential storage and recovery, with the Microsoft endpoints looped back.
struct AccountGraduationTests {
    private typealias Session = OAuthIdentityChoiceTests.Fixture

    private func fixture(_ body: (Session, LocalImport) async throws -> Void) async throws {
        try await OneDriveTests().loopback { peer in
            let mail = try OutlookOAuth.profile(UUID(uuidString:"33333333-3333-4333-8333-333333333333"))
            let drive = try OneDriveOAuth.profile(OneDriveTests.client)
            let host = OAuthCoordinator(providers:[drive,mail],transport:peer.transport)
            let package = try OneDriveTests().fixture(OneDriveService.routes)
            try await OAuthCoordinator.$current.withValue(host) {
                try await body(Session(peer,drivePackage:package),package)
            }
        }
    }

    private func bind(_ x: Session, area: Area, connection: UUID, root: String? = nil,
                      operations: [String]) async throws -> ComponentBinding {
        let service = root == nil ? "outlook" : "onedrive"
        var fields: [String:CJ] = ["area":.id(area.id),"kind":.string("connector"),
            "installation":.id(root == nil ? x.mail : x.drive),"entry":.string(service),
            "connection":.id(connection),"operations":.array(operations.map(CJ.string))]
        fields["resources"] = root.map { .array([.string($0)]) }
        _ = try await x.f.manage("bind",["binding":.object(fields)],as:x.f.remote.id)
        return try #require(await x.f.service.store.snapshot().bindings?.last)
    }

    private func retire(_ x: Session, school: UUID, remove: Bool, device: UUID) async throws {
        var fields: [String:CJ] = ["workspaceID":.id(x.workspace),"account":.id(school),"remove":.bool(remove)]
        let preview = try await x.f.manage("accountImpact",fields,as:device)
        #expect(preview["connections"] == .int(2))
        #expect(preview["components"]?.list.count == 2)
        #expect(preview["bindings"] == .int(3))
        #expect(preview["areas"] == .array([.string("Area"),.string("Second")]))
        #expect(preview["drafts"] == .int(remove ? 0 : 1))
        fields["remove"] = nil
        fields["preview"] = .id(try preview.identifier("preview"))
        let receipt = try await x.f.manage(remove ? "accountRemove" : "accountDisconnect",fields,as:device)
        #expect(receipt["local"] == .string(remove ? "removed" : "disconnected"))
        #expect(receipt["cleanupPending"] == .bool(false))
        #expect(receipt["results"]?.list.count == 2)
        #expect(receipt["results"]?.list.allSatisfy { $0["provider"] == .string("unsupported") } == true)
    }

    private func restore(_ x: Session, connection: UUID, binding: UUID, denied: UUID? = nil) async throws {
        var selection = ["workspaceID":CJ.id(x.workspace),"connection":.id(connection)]
        let preview = try await x.f.manage("recoveryPreview",selection,as:x.f.remote.id)
        let choices = try #require(preview["choices"]?.arrayValue)
        #expect(choices.filter { $0["reason"] == .string("available") }.map { $0["id"] } == [.id(binding)])
        if let denied {
            #expect(preview["lost"] == .array([.string("drive.write")]))
            #expect(choices.first { $0["id"] == .id(denied) }?["reason"] == .string("scope"))
            let invalid = selection.merging(["bindings":CJ.array([.id(denied)])]) { _,v in v }
            await #expect(throws:(any Error).self) { try await x.f.manage("restoreBindings",invalid) }
        }
        selection["bindings"] = .array([.id(binding)])
        #expect(try await x.f.manage("restoreBindings",selection)["restored"] == .int(1))
    }

    @Test func schoolAndPersonalAccountsStayIndependentThroughGraduation() async throws {
        try await fixture { x,_ in try await graduate(x) }
    }

    private func graduate(_ x: Session) async throws {
        let f = x.f, store = f.service.store
        let other = try await AccountFixture(x.peer.root.appending(path:"other-host"))
        let otherAccount = try await other.connect()
        let foreign = await other.service.store.snapshot()
        let schoolMail = try await x.request("oauthPoll",x.begin("outlook")).identifier("connection")
        let school = try #require(await store.snapshot().accounts.links[schoolMail]?.account)
        try x.peer.scenario("personal")
        let personal = try await x.request("oauthPoll",x.begin("outlook",local:true),local:true).identifier("connection")
        try x.peer.scenario("workspace")
        let drive = try await x.request("oauthPoll",x.begin("onedrive",identity:school,write:true)).identifier("connection")
        try x.peer.scenario("normal")
        let start = await store.snapshot()
        #expect(start.accounts.identities.count == 2)
        #expect(start.accounts.links[personal]?.account != school && start.accounts.links[drive]?.account == school)
        for (installation,area) in [(x.mail,f.area),(x.drive,f.area),(x.drive,f.second)] {
            let generation = try #require(start.installed?[installation.uuidString]?.generation)
            _ = try await x.request("join",["revision":.int(await store.snapshot().contextRevision ?? 0),
                "installation":.id(installation),"generation":.id(generation),"area":.id(area.id)])
        }
        let inbox = try await bind(x,area:f.area,connection:schoolMail,operations:["status"])
        let privateInbox = try await bind(x,area:f.area,connection:personal,operations:["status"])
        let write = try await bind(x,area:f.area,connection:drive,root:"D/F",operations:["browse","mkdir"])
        let read = try await bind(x,area:f.second,connection:drive,root:"D/S",operations:["browse"])
        let project = Project(name:"Coursework",areaID:f.area.id)
        let chat = Chat(title:"Saved notes",role:.task,areaID:f.area.id)
        let draft = UUID(), review = UUID()
        let mailPrincipal = try HostAccount.decode(#require(start.components.connections[schoolMail]))
        let drivePrincipal = try HostAccount.decode(#require(start.components.connections[drive]))
        let directory = try await x.request("accounts")
        let projection = try JSONEncoder().encode(directory)
        let persisted = try await store.inspect { _,tx in try tx.rows("SELECT payload FROM state") }
        for field in ["mail-refresh", "code_verifier", "id_token", "access_token"] {
            let marker = Data(field.utf8)
            #expect(projection.range(of:marker) == nil)
            #expect(!persisted.contains { $0.range(of:marker) != nil })
        }
        for field in [mailPrincipal.subject, drivePrincipal.generation.uuidString, "authorizedBy", "proof"] {
            #expect(projection.range(of:Data(field.utf8)) == nil)
        }
        let scope = try MailStorage.scope(mailPrincipal,binding:inbox)
        try await store.update { state in
            state.app.projects.append(project)
            state.app.chats.append(chat)
            var mail = state.components.mail ?? MailStorage()
            mail.drafts[draft] = .init(scope:scope,revision:UUID(),modified:.now,fields:["body":"school-only"])
            state.components.mail = mail
            state.components.receipts[review] = .object(["binding":.id(write.id),"status":.string("waiting"),
                                                         "payload":.string("do-not-replay")])
        }
        let target = ["workspaceID":CJ.id(x.workspace),"account":.id(school)]
        let stop = target.merging(["paused":CJ.bool(true)]) { _,v in v }
        await #expect(throws:(any Error).self) { try await other.manage("pauseAccount",stop) }
        _ = try await f.manage("pauseAccount",stop,as:f.remote.id)
        let paused = await store.snapshot()
        for id in [inbox.id,read.id,write.id] {
            #expect(throws:(any Error).self) { try paused.activeBinding(id) }
        }
        #expect(try paused.activeBinding(privateInbox.id).enabled)
        #expect(paused.components.mail?.drafts[draft] != nil)
        _ = try await f.manage("pauseAccount",target.merging(["paused":.bool(false)]) { _,v in v })
        let resumed = await store.snapshot()
        #expect(try resumed.activeBinding(write.id).enabled)
        #expect(resumed.components.receipts[review]?["status"] == .string("denied"))
        #expect(resumed.components.receipts[review]?["payload"] == nil)

        let original = try f.vault.read(drivePrincipal)
        let due = try HostAccountSecret(access:original.access,refresh:original.refresh,
            expiresAt:Int(Date.now.timeIntervalSince1970) + 30,oauth:original.oauth)
        try await f.vault.replace(due,for:drivePrincipal,expected:original.version,store:store)
        try x.peer.scenario("tenantdeny")
        await #expect(throws:(any Error).self) {
            try await OAuthCoordinator.current.credential(drivePrincipal,host:f.service.host,store:store,check:{})
        }
        let revoked = await store.snapshot()
        #expect(revoked.accountState(drive) == .reauthorizationRequired)
        #expect(try revoked.activeBinding(inbox.id).enabled)
        #expect(try revoked.activeBinding(privateInbox.id).enabled)
        try x.peer.scenario("normal")
        let renewed = try await x.request("oauthPoll",x.begin("onedrive",recovery:drive,local:true),local:true)
        #expect(renewed["connection"] == .id(drive))
        try await restore(x,connection:drive,binding:read.id,denied:write.id)
        let narrowed = await store.snapshot()
        #expect(try narrowed.activeBinding(read.id).enabled)
        #expect(throws:(any Error).self) { try narrowed.activeBinding(write.id) }
        #expect(narrowed.components.settings[read.id]?["resources"] == .array([.string("D/S")]))

        try await retire(x,school:school,remove:false,device:f.remote.id)
        let disconnected = await store.snapshot()
        #expect(disconnected.accountState(drive) == .disconnected && disconnected.accountState(schoolMail) == .disconnected)
        #expect(disconnected.components.mail?.drafts[draft] == nil)
        #expect(throws:(any Error).self) { try f.vault.read(mailPrincipal) }
        for (entry,id,binding) in [("onedrive",drive,read.id),("outlook",schoolMail,inbox.id)] {
            let auth = try await x.request("oauthPoll",x.begin(entry,recovery:id))
            #expect(auth["connection"] == .id(id))
            try await restore(x,connection:id,binding:binding)
        }
        let restored = await store.snapshot()
        #expect(try restored.activeBinding(inbox.id).enabled)
        #expect(try restored.activeBinding(read.id).enabled)
        #expect(throws:(any Error).self) { try restored.activeBinding(write.id) }
        let stale = try await x.begin("outlook",recovery:schoolMail)
        try await retire(x,school:school,remove:true,device:f.owner.id)
        await #expect(throws:(any Error).self) { try await x.request("oauthPoll",stale) }
        let reopened = try await AidesService(host:f.service.host)
        let done = await reopened.store.snapshot()
        #expect(done.accounts.identities[school] == nil && done.accounts.links[drive] == nil)
        #expect(done.accounts.links[schoolMail] == nil && done.accounts.links.count == 1)
        #expect(try done.activeBinding(privateInbox.id).enabled)
        #expect(done.components.connections[personal] == start.components.connections[personal])
        let survivor = try HostAccount.decode(#require(done.components.connections[personal]))
        let vault = f.service.host.directory.appending(path:"credentials/host-accounts")
        let files = try FileManager.default.contentsOfDirectory(atPath:vault.path)
        #expect(files == [survivor.generation.uuidString])
        #expect(done.app.projects.contains { $0.id == project.id })
        #expect(done.app.chats.contains { $0.id == chat.id })
        #expect(done.components.mail?.drafts[draft] == nil && done.components.settings[read.id] == nil)
        #expect(await other.service.store.snapshot().accounts == foreign.accounts)
        #expect(try other.vault.read(otherAccount).access == "synthetic-access")
    }

    @Test func reinstallingTheSamePackageCannotClaimPriorBindingsOrCallbacks() async throws {
        try await fixture { x,package in
            let f = x.f, store = f.service.store
            let mail = try await x.request("oauthPoll",x.begin("outlook")).identifier("connection")
            let school = try #require(await store.snapshot().accounts.links[mail]?.account)
            let drive = try await x.request("oauthPoll",x.begin("onedrive",identity:school)).identifier("connection")
            let before = await store.snapshot()
            let old = try #require(before.installed?[x.drive.uuidString])
            let generation = try #require(old.generation)
            _ = try await x.request("join",["revision":.int(before.contextRevision ?? 0),"installation":.id(x.drive),
                                             "generation":.id(generation),"area":.id(f.area.id)])
            let binding = try await bind(x,area:f.area,connection:drive,root:"D/F",operations:["browse"])
            let pending = try await x.begin("onedrive",recovery:drive)
            let original = try HostAccount.decode(#require(before.components.connections[drive]))
            _ = try await f.manage("uninstall",["installation":.id(x.drive)],as:f.remote.id)
            let replacement = try await store.update { state in
                try ComponentRegistry(workspace:f.service.host.directory).installReviewedFixture(package,id:"onedrive",state:&state)
                return try #require(state.installed?.values.first { $0.manifest.id == old.manifest.id })
            }
            let id = try #require(replacement.installation)
            #expect(id != x.drive && replacement.generation != generation)
            #expect(replacement.manifest.name == old.manifest.name && replacement.digest == old.digest)
            _ = try await x.request("join",["revision":.int(await store.snapshot().contextRevision ?? 0),
                "installation":.id(id),"generation":.id(try #require(replacement.generation)),"area":.id(f.area.id)])
            await #expect(throws:(any Error).self) { try await x.request("oauthPoll",pending) }
            let stale: CJ = .object(["installation":.id(id),"area":.id(f.area.id),"entry":.string("onedrive"),
                "kind":.string("connector"),"connection":.id(drive),"resources":.array([.string("D/F")]),
                "operations":.array([.string("browse")])])
            await #expect(throws:(any Error).self) { try await f.manage("bind",["binding":stale]) }
            let state = await store.snapshot()
            #expect(state.accounts.links[drive] == nil && state.components.settings[binding.id] == nil)
            #expect(state.accounts.links[mail]?.account == school && state.accountState(mail) == .active)
            #expect(throws:(any Error).self) { try f.vault.read(original) }
        }
    }
}
#endif
