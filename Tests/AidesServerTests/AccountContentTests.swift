import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct AccountContentTests {
    struct Fixture {
        let connection = UUID(), installation: UUID
        let draft = UUID(), review = UUID(), dispatch = UUID(), excerpt = UUID()
        let submission = UUID(), checkpoint = UUID(), reference = UUID().uuidString
        var binding: ComponentBinding
        let scope: String

        init(_ state: inout ServerState, service: String, installation: UUID = UUID(), area: UUID = UUID()) throws {
            self.installation = installation
            if state.workspaceID == nil { state.workspaceID = UUID() }
            let id = try #require(state.workspaceID)
            binding = ComponentBinding(area:area,component:installation.uuidString,kind:.connector,entry:service)
            binding.generation = UUID()
            let row = CJ.object(["id":.id(connection),"workspace":.id(id),"owner":.id(UUID()),
                "installation":.id(installation),"entry":.string(service),"declaration":.string(service),
                "origin":.string("https://example.invalid"),"name":.string("Demo"),"subject":.string("Demo"),
                "generation":.id(UUID()),"privateNetwork":.bool(false),"method":.string("oauth"),
                "permissions":.array([.string("mail.draft")])])
            let principal = try HostAccount.decode(row)
            scope = try MailStorage.scope(principal,binding:binding)
            if state.bindings == nil { state.bindings = [] }
            state.bindings?.append(binding)
            state.components.settings[binding.id] = .object(["connection":.id(connection)])
            state.components.connections[connection] = row
            var mail = state.components.mail ?? MailStorage()
            mail.drafts[draft] = .init(scope:scope,revision:UUID(),modified:.now,fields:["body":"private draft"])
            mail.remote[reference] = .init(scope:scope,origin:nil,digest:"opaque")
            mail.submissions[submission] = MailSubmission(operation:submission,scope:scope,key:reference,email:"private",
                identity:"private",baseline:"private",blob:"private",sent:"private",drafts:"private")
            state.components.mail = mail
            state.components.receipts[review] = .object(["binding":.id(binding.id),"status":.string("waiting"),
                "payload":.string("private"),"summary":.string("private"),"review":.string("private")])
            state.components.receipts[dispatch] = .object(["binding":.id(binding.id),"status":.string("dispatching"),
                "evidence":.string("private"),"digest":.string("opaque")])
            state.components.receipts[excerpt] = .object(["binding":.id(binding.id),"status":.string("excerpt"),
                "preview":.string("private")])
            state.context.pageResults[dispatch] = .init(data:.string("private"),device:UUID(),expires:.distantFuture)
            state.components.rules[checkpoint] = .object(["binding":.id(binding.id),"result":.string("private")])
            if state.components.sync == nil { state.components.sync = [:] }
            state.components.sync?[checkpoint] = Data("private".utf8)
        }

        func expectRetained(_ state: ServerState) {
            #expect(state.components.mail?.drafts[draft]?.scope == scope)
            #expect(state.components.mail?.remote[reference]?.scope == scope)
            #expect(state.components.mail?.submissions[submission]?.scope == scope)
            #expect(state.components.sync?[checkpoint] != nil)
            #expect(state.components.rules[checkpoint]?["result"] != nil)
        }

        func expectFenced(_ state: ServerState) {
            #expect(state.components.receipts[review]?["status"] == .string("denied"))
            #expect(state.components.receipts[review]?["payload"] == nil)
            #expect(state.components.receipts[review]?["summary"] == nil)
            #expect(state.components.receipts[dispatch]?["status"] == .string("unknown"))
            #expect(state.components.receipts[dispatch]?["evidence"] == nil)
            #expect(state.components.receipts[dispatch]?["digest"] == .string("opaque"))
            #expect(state.components.receipts[excerpt] == nil)
            #expect(state.context.pageResults[dispatch] == nil)
        }

        func expectPurged(_ state: ServerState) {
            expectFenced(state)
            #expect(state.components.mail?.drafts[draft] == nil)
            #expect(state.components.mail?.remote[reference] == nil)
            #expect(state.components.mail?.submissions[submission] == nil)
            #expect(state.components.mail?.owners?[scope] == nil)
            #expect(state.components.sync?[checkpoint] == nil)
            #expect(state.components.rules[checkpoint]?["result"] == nil)
        }
    }

    @Test(arguments:["outlook","gmail","fastmail","imap","smtp","icloud","icloudsmtp"])
    func ownershipAndRedaction(_ service: String) throws {
        var state = ServerState()
        let first = try Fixture(&state,service:service)
        let other = try Fixture(&state,service:service,installation:first.installation)
        let ids: Set<UUID> = [first.connection]
        let original = try state.accountCleanupImpact(ids,removing:false)
        for field in ["drafts","remoteReferences","submissions","reviews","checkpoints"] {
            #expect(original[field] == .int(1))
        }
        #expect(!String(decoding:try JSONEncoder().encode(original),as:UTF8.self).contains("private"))
        #expect(try state.accountCleanupImpact(ids,removing:false) == original)
        #expect(try state.accountCleanupImpact(ids,removing:true) != original)
        state.components.mail?.drafts[first.draft] = .init(scope:first.scope,revision:UUID(),modified:.now,fields:["body":"edited"])
        #expect(try state.accountCleanupImpact(ids,removing:false) != original)
        var paused = state
        paused.clearConnectionTickets(ids)
        first.expectFenced(paused)
        first.expectRetained(paused)
        other.expectRetained(paused)
        #expect(paused.components.receipts[other.review]?["payload"] != nil)
        state.indexLegacyMailScopes()
        state.indexLegacyMailScopes()
        #expect(state.components.mail?.owners?.count == 2)
        state.components.mail = try JSONDecoder().decode(MailStorage.self,from:JSONEncoder().encode(state.components.mail))
        state.bindings?[0].generation = UUID()
        let independent = ComponentDataset(area:first.binding.area,name:"Independent",definition:ComponentDataset.documents,
                                           manager:first.installation)
        state.components.datasets[independent.id] = independent
        try state.purgeAccountContent(ids,removing:false)
        try state.purgeAccountContent(ids,removing:true)
        first.expectPurged(state)
        other.expectRetained(state)
        #expect(state.components.receipts[other.review]?["payload"] != nil)
        #expect(state.components.datasets[independent.id]?.name == "Independent")
        #expect(try state.accountCleanupImpact(ids,removing:true)["drafts"] == .int(0))
    }
}

extension AccountContentTests {
    @Test func uninstallAndDetachDoNotCrossInstallationsOrAreas() throws {
        var state = ServerState()
        let first = try Fixture(&state,service:"outlook")
        let shared = try Fixture(&state,service:"outlook",installation:first.installation)
        let surviving = try Fixture(&state,service:"outlook")
        let set = ComponentDataset(area:first.binding.area,name:"Saved copy",definition:ComponentDataset.documents,
                                   manager:first.installation)
        state.components.datasets[set.id] = set
        // Two Areas use the same connection. Their mail is separately owned.
        let principal = try HostAccount.decode(#require(state.components.connections[first.connection]))
        let scope = try MailStorage.scope(principal,binding:shared.binding)
        state.components.settings[shared.binding.id] = .object(["connection":.id(first.connection)])
        state.components.mail?.drafts[shared.draft] = .init(scope:scope,revision:UUID(),modified:.now,fields:["body":"other Area"])
        state.indexLegacyMailScopes()
        var detached = state
        detached.detach([first.binding.id])
        first.expectPurged(detached)
        #expect(detached.components.mail?.drafts[shared.draft]?.scope == scope)
        #expect(detached.components.connections[first.connection] != nil)
        surviving.expectRetained(detached)
        state.uninstallComponent(first.installation.uuidString)
        first.expectPurged(state)
        #expect(state.components.mail?.drafts[shared.draft] == nil)
        #expect(state.components.connections[first.connection] == nil)
        #expect(state.components.connections[shared.connection] == nil)
        #expect(state.components.connections[surviving.connection] != nil)
        #expect(state.components.datasets[set.id]?.manager == nil)
        #expect(state.components.datasets[set.id]?.name == "Saved copy")
        surviving.expectRetained(state)
    }

    @Test(arguments:["googledrive","gmail","gmailagent"])
    func rotationAndProviderRevocationForgetRestrictedSelections(_ service: String) throws {
        var state = ServerState()
        let drive = try Fixture(&state,service:service)
        let other = try Fixture(&state,service:"onedrive")
        let settings = CJ.object(["connection":.id(drive.connection),"resources":.array([.string("restricted folder")]),
                                  "configuration":.object(["root":.string("restricted folder")])])
        state.components.settings[drive.binding.id] = settings
        state.components.settings[other.binding.id] = .object(["connection":.id(other.connection),"resources":.array([.string("folder")])])
        let ids: Set<UUID> = [drive.connection,other.connection]
        #expect(try state.accountCleanupImpact(ids,removing:false)["resourceSelections"] == .int(1))
        #expect(try state.accountCleanupImpact(ids,removing:true)["resourceSelections"] == .int(2))
        state.retireAccount(drive.connection)
        drive.expectPurged(state)
        #expect(state.components.settings[drive.binding.id] == .object(["connection":.id(drive.connection)]))
        #expect(state.bindings?.first?.enabled == false)
        #expect(state.bindings?.first?.generation != drive.binding.generation)
        other.expectRetained(state)
    }

    @Test func imapReplyLosesReviewAndDerivedDraftOnly() throws {
        var state = ServerState()
        let inbox = try Fixture(&state,service:"imap")
        let sender = try Fixture(&state,service:"smtp",installation:inbox.installation,area:inbox.binding.area)
        let page = ComponentBinding(area:inbox.binding.area,component:inbox.installation.uuidString,kind:.view,entry:"imap")
        state.bindings?.append(page)
        state.components.settings[page.id] = .object(["connector":.id(inbox.binding.id)])
        let source = "imap1." + page.id.uuidString + ".opaque.opaque"
        let reply = UUID(), ticket = UUID()
        state.components.mail?.drafts[reply] = .init(scope:sender.scope,revision:UUID(),modified:.now,fields:["source":source])
        state.components.receipts[ticket] = .object(["binding":.id(sender.binding.id),"status":.string("waiting"),
            "payload":.object(["input":.object(["source":.string(source)])])])
        let unrelated = try Fixture(&state,service:"outlook",installation:inbox.installation,area:inbox.binding.area)
        state.components.mail?.drafts[unrelated.draft] = .init(scope:unrelated.scope,revision:UUID(),modified:.now,
                                                            fields:["source":source])
        let preview = try state.accountCleanupImpact([inbox.connection],removing:false)
        #expect(preview["drafts"] == .int(2))
        #expect(preview["reviews"] == .int(2))
        state.retireAccount(inbox.connection)
        #expect(state.components.mail?.drafts[reply] == nil)
        #expect(state.components.receipts[ticket]?["status"] == .string("denied"))
        #expect(state.components.receipts[sender.review]?["status"] == .string("waiting"))
        sender.expectRetained(state)
        unrelated.expectRetained(state)
    }

    @Test func abortedTransactionPreservesOriginalAndRetryPersists() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        var state = ServerState()
        let first = try Fixture(&state,service:"gmail")
        let other = try Fixture(&state,service:"fastmail")
        let store = try StateStore<ServerState>(directory:root,defaultState:state)
        await #expect(throws:ComponentAdapterError.conflict) {
            try await store.update { candidate in
                candidate.retireAccount(first.connection)
                throw ComponentAdapterError.conflict
            }
        }
        first.expectRetained(await store.snapshot())
        let rollback = try #require(try StateStore<ServerState>.readExisting(directory:root))
        first.expectRetained(rollback)
        try await store.auxiliary { _, tx in
            try tx.write("CREATE TRIGGER fail_cleanup AFTER UPDATE ON state BEGIN SELECT RAISE(ABORT,'unavailable'); END")
        }
        await #expect(throws:StorageError.self) {
            try await store.update { candidate in candidate.retireAccount(first.connection) }
        }
        first.expectRetained(await store.snapshot())
        first.expectRetained(try #require(try StateStore<ServerState>.readExisting(directory:root)))
        try await store.auxiliary { _, tx in try tx.write("DROP TRIGGER fail_cleanup") }
        try await store.update { candidate in candidate.retireAccount(first.connection) }
        let reopened = try #require(try StateStore<ServerState>.readExisting(directory:root))
        first.expectPurged(reopened)
        other.expectRetained(reopened)
    }
}

extension AccountContentTests {
    @Test func migrationKeepsOnlyProvableOwnershipAndReleasesItAtUninstall() throws {
        var state = ServerState()
        let first = try Fixture(&state,service:"imap")
        let other = try Fixture(&state,service:"imap")
        let orphan = UUID()
        state.components.mail?.drafts[orphan] = .init(scope:"unprovable",revision:UUID(),modified:.now,fields:[:])
        var payload = try #require(try JSONSerialization.jsonObject(with:AppJSON.encoder().encode(state)) as? [String:Any])
        payload["schemaVersion"] = 3
        payload["accounts"] = nil
        let legacy = try JSONSerialization.data(withJSONObject:payload)
        let migrated = try #require(try ServerState.migrate(legacy,rows:[:]))
        var updated = try AppJSON.decoder().decode(ServerState.self,from:migrated)
        #expect(updated.components.mail?.owners?[first.scope]?.binding == first.binding.id)
        #expect(updated.components.mail?.owners?[other.scope]?.connection == other.connection)
        #expect(updated.components.mail?.owners?["unprovable"] == nil)
        #expect(try ServerState.migrate(migrated,rows:[:]) == nil)
        let identity = try #require(updated.accounts.links[first.connection]?.account)
        updated.accounts.links[other.connection]?.account = identity
        updated.accounts.links[first.connection]?.status = .disconnected
        updated.accounts.links[first.connection]?.recovery = .object(["row":try #require(updated.components.connections[first.connection])])
        updated.components.connections[first.connection] = nil
        updated.reconcileAccounts()
        updated.uninstallComponent(first.installation.uuidString)
        #expect(updated.accounts.links[first.connection] == nil)
        #expect(updated.accounts.links[other.connection]?.account == identity)
        #expect(updated.accounts.identities[identity] != nil)
        #expect(updated.components.mail?.drafts[orphan] != nil)
        var isolated = ServerState()
        isolated.components.mail = MailStorage()
        isolated.components.mail?.drafts[orphan] = updated.components.mail?.drafts[orphan]
        #expect(isolated.containsUserData(ignoringLocalDevice:nil))
        try updated.validateAccounts()
        first.expectPurged(updated)
        other.expectRetained(updated)
    }
}

#if DEBUG
extension AccountContentTests {
    @Test func suspendAndResumePreserveDraftButRejectStaleWrite() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let fixture = try await AccountFixture(root)
        let principal = try await fixture.connect(as:fixture.remote.id)
        let (binding, _) = try await fixture.bind(principal,in:fixture.area)
        let store = fixture.service.store
        let initial = await store.snapshot()
        let account = try #require(initial.accounts.links[principal.id]?.account)
        let settings = try #require(initial.components.settings[binding.id])
        let input = SMTPMessageTests.input(["local":.string(""),"revision":.string("")])
        let route = ServiceRoute(profile:"main",operation:"localdraft",action:"create",origin:principal.origin,
            endpoint:.specialized,methods:["token"],scopes:["mail.draft"],callers:["view"],inputs:[])
        func session(_ state: ServerState) throws -> ServiceSession {
            var request = HostRequest(input:input,operation:.object(["connection":.string("main")]),
                execution:.object([:]),settings:settings,action:"create",capability:"service",caller:"view",profile:"main",
                binding:binding,device:fixture.remote.id,id:UUID(),target:principal.owner,directory:nil,
                host:fixture.service.host,store:store,selector:nil,localModel:nil,conditional:nil,check:{},credential:{nil})
            request.accountLease = try state.connectionLease(principal.id)
            return ServiceSession(request,route:route,transport:.init(),account:principal,endpoint:nil)
        }
        let before = try session(initial)
        let scope = try MailStorage.scope(before)
        try await store.update { state in
            state.components.receipts[before.request.id] = .object(["status":.string("dispatching"),"binding":.id(binding.id)])
        }
        let saved = try await MailStorage.offline(before)
        let draft = try saved.identifier("local")
        let old = await store.snapshot()
        #expect(old.components.mail?.owners?[scope]?.connection == principal.id)
        func pause(_ active: Bool) async throws {
            _ = try await fixture.manage("pauseAccount",["workspaceID":.id(principal.workspace),
                "account":.id(account),"paused":.bool(active)],as:fixture.remote.id)
        }
        try await pause(true)
        let suspended = await store.snapshot()
        #expect(suspended.components.mail?.drafts[draft]?.scope == scope)
        #expect(throws:(any Error).self) { _ = try MailStorage.validateGrant(before,in:suspended) }
        try await pause(false)
        let resumed = await store.snapshot()
        #expect(resumed.components.mail?.drafts[draft]?.scope == scope)
        #expect(throws:(any Error).self) { _ = try MailStorage.validateGrant(before,in:resumed) }
        let fresh = try session(resumed)
        #expect(try MailStorage.validateGrant(fresh,in:resumed).connection == principal.id)
        await #expect(throws:(any Error).self) {
            try await MailStorage.remember(.init(scope:scope,origin:nil,digest:"late"),key:"late",session:before)
        }
        #expect(await store.snapshot().components.mail?.remote["late"] == nil)
        _ = try await fixture.service.revoke(fixture.remote.id,deviceID:fixture.owner.id)
        let unpaired = await store.snapshot()
        #expect(unpaired.components.mail?.drafts[draft]?.scope == scope)
        #expect(unpaired.components.connections[principal.id] != nil)
        #expect(try fixture.vault.read(principal).access == "synthetic-access")
    }
}
#endif
