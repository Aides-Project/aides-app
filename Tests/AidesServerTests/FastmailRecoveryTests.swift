import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct FastmailRecoveryTests {
    @Test func redactOldRecoveryOnStartupWithoutTouchingActiveConnections() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        var state = ServerState()
        let old = try AccountContentTests.Fixture(&state,service:"fastmail")
        let active = try AccountContentTests.Fixture(&state,service:"fastmail",installation:old.installation)
        state.indexLegacyMailScopes()
        let id = old.connection
        var source = try #require(state.components.connections[id]?.objectValue)
        source["subject"] = .string("LegacyJMAPSubject")
        source["origin"] = .string(JMAPSession.origin)
        let account = try HostAccount.decode(.object(source))
        state.components.connections[id] = .object(source)
        state.reconcileAccounts()
        let identity = try #require(state.accounts.links[id]?.account)
        let proof = try #require(try OAuthIdentityNamespace.fastmail.proof(subject:account.subject,workspace:account.workspace))
        state.accounts.identities[identity]?.proof = proof
        let store = try StateStore<ServerState>(directory:root,defaultState:state)
        // Simulate the on-disk shape produced before JMAP subjects were redacted.
        state.accounts.links[id]?.status = .disconnected
        state.accounts.links[id]?.recovery = .object(["row":.object(source),"choices":.array([])])
        state.components.connections[id] = nil
        var inconsistent = state
        inconsistent.accounts.identities[identity]?.proof = nil
        inconsistent.reconcileAccounts()
        let unverified = try HostAccount.decode(#require(inconsistent.accounts.links[id]?.recovery?["row"]))
        #expect(unverified.subject != account.subject)
        #expect(!AccountRecovery.sameSubject(unverified,account,proof:proof))
        let payload = try state.workspaceSnapshot()
        try await store.auxiliary { _,tx in
            try tx.write("UPDATE state SET payload=? WHERE id=1",[.blob(payload)])
            try tx.write("CREATE TABLE migration_backup AS SELECT * FROM state")
        }
        let reopened = try StateStore<ServerState>(directory:root,defaultState:ServerState())
        let host = try Host(environment:["AIDES_DATA_DIR":root.path])
        let vault = HostAccountVault(host:host)
        try await vault.reconcile(reopened)
        try await vault.reconcile(reopened)
        let applied = try #require(try StateStore<ServerState>.readExisting(directory:root))
        #expect(applied.components.connections[active.connection] == state.components.connections[active.connection])
        active.expectRetained(applied)
        old.expectPurged(applied)
        #expect(applied.accounts.identities[identity]?.proof == proof)
        let prior = try HostAccount.decode(#require(applied.accounts.links[id]?.recovery?["row"]))
        #expect(prior.subject != account.subject)
        #expect(AccountRecovery.sameSubject(prior,account,proof:proof))
        let differentWorkspace = try OAuthIdentityNamespace.fastmail.proof(subject:account.subject,workspace:UUID())
        #expect(!AccountRecovery.sameSubject(prior,account,proof:differentWorkspace))
        source["subject"] = .string("OtherJMAPSubject")
        #expect(try !AccountRecovery.sameSubject(prior,HostAccount.decode(.object(source)),proof:proof))
        let copies = try await reopened.inspect { _,tx in
            try tx.number("SELECT count(*) FROM sqlite_master WHERE name='migration_backup'")
        }
        #expect(copies == 0)
        #expect(!String(decoding:try applied.workspaceSnapshot(),as:UTF8.self).contains(account.subject))
    }
}
