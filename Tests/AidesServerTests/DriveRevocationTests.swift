#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct DriveRevocationTests {
    @Test(arguments:["googledrive","googledriveagent","gmail","gmailagent","fastmail"])
    func rejectedGrantCleanupSurvivesAnUnlinkFailure(_ profile: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let sibling = try await f.connect()
        let original = try await f.connect()
        let (source,_) = try await f.bind(original,in:f.area)
        let store = f.service.store
        let id = original.id
        let raw = "syntheticProviderSubject"
        let namespace = profile == "fastmail" ? OAuthIdentityNamespace.fastmail : OAuthIdentityNamespace(provider:"Google",domain:"google")
        let proof = try #require(try namespace.proof(subject:raw,workspace:original.workspace))
        let account = try await store.update { state in
            // Seed a synthetic principal, deliberately bypassing registration.
            // No external OAuth, API or keychain access is made in this test.
            var row = try #require(state.components.connections[id]?.objectValue)
            row["subject"] = .string(raw)
            row["entry"] = .string(profile)
            row["declaration"] = .string(profile)
            row["method"] = .string("oauth")
            let origins = [DriveUse.view:GoogleDriveOAuth.origin, DriveUse.agent:GoogleDriveAgentOAuth.origin,
                           "gmail":GmailOAuth.origin, "gmailagent":GmailAgentOAuth.origin,"fastmail":JMAPSession.origin]
            row["origin"] = .string(try #require(origins[profile]))
            state.components.connections[id] = .object(row)
            let identity = try #require(state.accounts.links[id]?.account)
            state.accounts.identities[identity]?.proof = proof
            state.components.settings[source.id] = .object(["connection":.id(id),
                "resources":.array([.string("sensitive-selected-id")]),"operations":.array([.string("find")])])
            return try HostAccount.decode(.object(row))
        }
        var uncertain = await store.snapshot()
        _ = try uncertain.requireReauthorization(id,retired:false)
        #expect(uncertain.accountState(id) == .reauthorizationRequired)
        #expect(uncertain.components.settings[source.id]?["resources"] == nil)
        #expect(uncertain.components.connections[id] != nil)
        #expect(uncertain.accountState(sibling.id) == .active)
        let path = root.appending(path:"credentials/host-accounts")
        try FileManager.default.setAttributes([.posixPermissions:0o755],ofItemAtPath:path.path)
        let key = try await store.update { state in
            _ = try state.requireReauthorization(id,retired:true)
            return try #require(try state.journalRevokedGrant(account))
        }
        try await f.vault.removeRevoked(account,cleanup:key,store:store)
        let blocked = await store.snapshot()
        #expect(blocked.accountState(id) == .reauthorizationRequired)
        #expect(blocked.accountState(sibling.id) == .active)
        #expect(blocked.components.settings[source.id]?["resources"] == nil)
        #expect(try blocked.retirementReceipts().first?.projection["cleanupPending"] == .bool(true))
        let prior = try HostAccount.decode(#require(blocked.accounts.links[id]?.recovery?["row"]))
        #expect(prior.subject != raw)
        #expect(AccountRecovery.sameSubject(prior,account,proof:proof))
        #expect(!AccountRecovery.sameSubject(prior,sibling,proof:proof))
        #expect(!AccountRecovery.sameSubject(prior,account,proof:nil))
        for data in try [blocked.workspaceSnapshot()] + Array(blocked.workspaceRows().values) {
            let text = String(decoding:data,as:UTF8.self)
            #expect(!text.contains(raw) && !text.contains("sensitive-selected-id"))
        }
        let reopened = try await AidesService(host:f.service.host)
        try FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:path.path)
        let gateway = OperationGateway(registry:ComponentRegistry(workspace:f.service.host.directory))
        let retry = CJ.object(["action":.string("accountCleanup"),"workspaceID":.id(account.workspace),
            "revision":.int(await reopened.store.snapshot().contextRevision ?? 0),"receipt":.id(key)])
        #expect(try await gateway.manage(retry,device:f.remote.id,service:reopened)["cleanupPending"] == .bool(false))
        #expect(throws:ComponentAdapterError.self) { try f.vault.read(account) }
        #expect(try f.vault.read(sibling).access == "synthetic-access")
    }
}
#endif
