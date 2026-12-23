import Foundation
import Testing
@testable import AidesCore
@testable import AidesServer

struct WorkspaceAccountMigrationTests {
    typealias Store = StateStore<ServerState>

    // Synthetic schema-3 wire records frozen against 0.8.0 (9d4969f9) and
    // the paired authorization branch (c9c1d80). Not encoded by ServerState.
    private func legacy(paired: Bool, corrupted: Bool = false) -> Data {
        let audit = paired ? #","authorizedBy":"00000000-0000-4000-8000-000000000003""# : ""
        let key = corrupted ? "99999999" : "00000000"
        return Data(#"""
        {
          "schemaVersion":3,"contextRevision":5,"workspaceID":"00000000-0000-4000-8000-000000000001",
          "app":{"revision":6,"threads":[],"projects":[],"models":[],"devices":[],
            "settings":{"preference":"","preferenceRevision":0},
            "metrics":{"requests":5,"inputTokens":7,"outputTokens":9,"storageBytes":0,"networkBytes":0,"processMemoryBytes":0}},
          "tokenOwners":{},"legacy":{"tasks":[],"fields":{},"blockedIDs":[],"blockedChats":[]},"runs":[],
          "bindings":[{"id":"00000000-0000-4000-8000-000000000010","area":"00000000-0000-4000-8000-000000000011",
            "component":"00000000-0000-4000-8000-000000000008","kind":"connector","entry":"source","enabled":true,
            "manual":false,"eligible":true,"version":2,"generation":"00000000-0000-4000-8000-000000000012","projects":[]}],
          "components":{"datasets":[],"rules":[],"directories":[],"receipts":[],
            "settings":["00000000-0000-4000-8000-000000000010",{"connection":"00000000-0000-4000-8000-000000000004",
                "operations":["list"],"resources":["chosen-root"]}],
            "connections":["00000000-0000-4000-8000-000000000004",
              {"id":"\#(key)-0000-4000-8000-000000000004","generation":"00000000-0000-4000-8000-000000000005",
               "workspace":"00000000-0000-4000-8000-000000000001","owner":"00000000-0000-4000-8000-000000000002"\#(audit),
               "installation":"00000000-0000-4000-8000-000000000008","entry":"source","declaration":"mail",
               "origin":"https://example.org","name":"Shared","subject":"synthetic","method":"oauth",
               "privateNetwork":false,"permissions":["list"]},
              "00000000-0000-4000-8000-000000000006",
              {"id":"00000000-0000-4000-8000-000000000006","installation":"00000000-0000-4000-8000-000000000008",
               "entry":"source","name":"Shared","origin":"https://example.org"}]}}
        """#.utf8)
    }

    @Test(arguments:[false,true])
    func interruptedUpgradePreservesBothFormatsAndRejectsDanglingIdentity(_ paired: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let seed = try Store(directory:root, defaultState:ServerState())
        let original = legacy(paired:paired)
        try await seed.auxiliary { _,tx in
            try tx.write("UPDATE state SET payload=? WHERE id=1", [.blob(original)])
            try tx.write("CREATE TRIGGER interrupt AFTER UPDATE ON state BEGIN SELECT RAISE(ABORT,'interrupted'); END")
        }
        #expect(throws:StorageError.self) { _ = try Store(directory:root,defaultState:ServerState()) }
        let unchanged = try await seed.inspect { _,tx in try tx.rows("SELECT payload FROM state") }
        #expect(unchanged == [original])
        try await seed.auxiliary { _,tx in try tx.write("DROP TRIGGER interrupt") }
        let active = try Store(directory:root, defaultState:ServerState())
        let migrated = await active.snapshot()
        let backup = try await active.inspect { _,tx in try tx.rows("SELECT payload FROM migration_backup") }
        #expect(backup == [original])
        #expect(migrated.accounts.identities.count == 2 && migrated.accounts.links.count == 2)
        #expect(migrated.accounts.identities.values.allSatisfy { $0.proof == nil && $0.name == "Shared" })
        #expect(migrated.schemaVersion == 4 && migrated.contextRevision == 5 && migrated.app.metrics.requests == 5)
        let binding = try #require(migrated.bindings?.first)
        let settings = try #require(migrated.components.settings[binding.id])
        let id = try settings.identifier("connection")
        let host = try HostAccount.decode(#require(migrated.components.connections[id]))
        #expect(host.scopes == ["list"] && settings["resources"]?.strings == ["chosen-root"])
        #expect((host.authorizedBy != nil) == paired)
        #expect(host.generation.uuidString.hasSuffix("000005") && host.owner.uuidString.hasSuffix("000002"))
        #expect(binding.generation?.uuidString.hasSuffix("000012") == true && binding.version == 2 && binding.enabled)
        let reopened = try Store(directory:root,defaultState:ServerState())
        let again = await reopened.snapshot()
        #expect(again.accounts == migrated.accounts)
        #expect(again.components.connections == migrated.components.connections)
        #expect(again.components.settings == migrated.components.settings)
        var damaged = again
        damaged.accounts.links[id] = nil
        let broken = try damaged.workspaceSnapshot()
        try await reopened.auxiliary { _,tx in try tx.write("UPDATE state SET payload=? WHERE id=1",[.blob(broken)]) }
        #expect(throws:StorageError.self) { _ = try Store(directory:root,defaultState:ServerState()) }
    }

    @Test func invalidLegacyIDCannotBecomeNewGrant() throws {
        #expect(throws:StorageError.self) { _ = try ServerState.migrate(legacy(paired:true,corrupted:true), rows:[:]) }
    }
}
