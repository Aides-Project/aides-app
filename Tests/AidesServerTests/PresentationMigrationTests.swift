import Foundation
import Testing
@testable import AidesCore
@testable import AidesServer

struct PresentationMigrationTests {
    typealias Store = StateStore<ServerState>

    // Reduced synthetic 0.8.2 workspace. Inject optional fields an old writer
    // never understood. Neither those fields nor the fenced text can be trusted.
    private var v4: Data {
        Data(#"""
        {
          "schemaVersion":4,"workspaceID":"00000000-0000-4000-8000-000000000001",
          "accounts":{"links":[],"identities":[]},"tokenOwners":{},"runs":[],
          "components":{"connections":[],"datasets":[],"receipts":[],"directories":[],"settings":[],"rules":[]},
          "legacy":{"tasks":[],"blockedChats":[],"fields":{},"blockedIDs":[]},
          "app":{"revision":0,"projects":[],"models":[],"devices":[],
            "threads":[{"id":"00000000-0000-4000-8000-000000000002","role":"task","title":"History",
              "messages":[{"id":"00000000-0000-4000-8000-000000000003","role":"assistant",
              "createdAt":"2026-12-26T00:53:46Z","text":"```canvas\n{}\n```",
              "presentation":{"version":1,"revision":1,"blocks":[{"id":"b1","kind":"canvas","fallback":"do not trust"}]}},
              {"id":"00000000-0000-4000-8000-000000000004","role":"assistant",
              "createdAt":"2026-12-26T00:53:47Z","text":"expired",
              "privateReply":{"text":"private","expires":"2099-01-01T00:00:00Z"}}]}],
            "settings":{"preference":"","preferenceRevision":0},
            "metrics":{"requests":5,"inputTokens":7,"outputTokens":9,"storageBytes":0,"networkBytes":0,"processMemoryBytes":0}}
        }
        """#.utf8)
    }

    @Test func versionFourUpgradesOnlyAfterACompleteCommit() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let seed = try Store(directory: root, defaultState: ServerState())
        let original = v4
        try await seed.auxiliary { _, tx in
            try tx.write("UPDATE state SET payload=? WHERE id=1", [.blob(original)])
            try tx.write("CREATE TRIGGER fail AFTER UPDATE ON state BEGIN SELECT RAISE(ABORT,'fault'); END")
        }
        #expect(try Store.readExisting(directory: root)?.schemaVersion == ServerState.currentSchema)
        #expect(throws: StorageError.self) { _ = try Store(directory: root, defaultState: ServerState()) }
        let unchanged = try await seed.inspect { _, tx in try tx.rows("SELECT payload FROM state") }
        #expect(unchanged == [original])
        try await seed.auxiliary { _, tx in try tx.write("DROP TRIGGER fail") }
        let upgraded = try Store(directory: root, defaultState: ServerState())
        let disk = try await upgraded.inspect { _, tx in try tx.rows("SELECT payload FROM state") }
        let backup = try await upgraded.inspect { _, tx in try tx.rows("SELECT payload FROM migration_backup") }
        #expect(backup == [original])
        let current = try #require(disk.first)
        #expect(try ServerState.migrate(current, rows: [:]) == nil)
        let reopened = try Store(directory: root, defaultState: ServerState())
        let again = try await reopened.inspect { _, tx in try tx.rows("SELECT payload FROM state") }
        #expect(again == disk)
        let state = await reopened.snapshot()
        #expect(state.schemaVersion == ServerState.currentSchema && state.app.metrics.requests == 5 && state.artifacts.isEmpty)
        let messages = try #require(state.app.chats.first?.messages)
        #expect(messages.map(\.text) == ["```canvas\n{}\n```", "expired"])
        #expect(messages.first?.id.uuidString == "00000000-0000-4000-8000-000000000003")
        #expect(messages.allSatisfy { $0.presentation == nil && $0.privateReplyExpiry == nil })
    }

    @Test func oldSnapshotCannotAuthorizeNewRows() {
        #expect(throws: StorageError.self) {
            _ = try ServerState.migrate(v4, rows: ["artifact:" + UUID().uuidString: Data("{}".utf8)])
        }
    }
}
