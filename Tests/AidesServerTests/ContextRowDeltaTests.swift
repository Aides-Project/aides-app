@testable import AidesCore
@testable import AidesServer
import Foundation
import Testing

struct ContextRowDeltaTests {
    @Test func changedRowsStayAtomicAcrossRollbackReopenAndReplacement() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let conversation = ContinuityConversation(fixture: f)
        let first = try await conversation.reply("One ordinary round.")
        let id = first.claim.run.id
        let note = ContextNote(scope: .global, value: "Caf\u{00e9}")
        let store = f.service.store
        try await store.update { state in
            state.context.notes[note.id] = note
            state.revise()
        }

        // Start with freshly decoded rows. Preserve a stale copy across
        // both an aborted transaction and a successful nested mutation.
        let directory = f.service.host.directory
        let fresh = try StateStore(directory: directory, defaultState: ServerState.newWorkspace())
        let original = await fresh.snapshot()
        let saved = try original.workspaceRows()
        let call = try #require(original.context.calls.first { $0.value.taskID == id }?.key)
        try await fresh.auxiliary { _, tx in
            try tx.write("""
                CREATE TRIGGER test_fail BEFORE INSERT ON context_v1 WHEN NEW.key LIKE 'trace:%'
                BEGIN SELECT RAISE(ABORT, 'fixture'); END
                """)
        }
        @Sendable func change(_ state: inout ServerState) {
            state.context.traces[id]?.omissions.append("Changed")
            state.context.requests[id]?.componentLocale = "en-US"
            state.context.calls[call]?.networkBytes = 191
            state.context.notes[note.id]?.value = "Cafe\u{0301}"
            state.revise()
        }
        await #expect(throws: StorageError.self) { try await fresh.update(change) }
        #expect(try await fresh.snapshot().workspaceRows() == saved)
        #expect(try StateStore<ServerState>.readExisting(directory: directory)?.workspaceRows() == saved)
        try await fresh.auxiliary { _, tx in try tx.write("DROP TRIGGER test_fail") }
        try await fresh.update(change)
        let changed = await fresh.snapshot()
        #expect(try original.workspaceRows() == saved)
        let changedRows = try changed.workspaceRows()
        #expect(changedRows.count == saved.count)
        #expect(changedRows.filter { saved[$0.key] != $0.value }.count == 4)
        #expect(try StateStore<ServerState>.readExisting(directory: directory)?.workspaceRows() == changedRows)
        try await fresh.update { state in
            state.context = original.context
            state.context.notes[note.id] = nil
            state.revise()
        }
        let final = try #require(try StateStore<ServerState>.readExisting(directory: directory))
        #expect(try final.workspaceRows() == saved.filter { $0.key != "note:" + note.id.uuidString })
    }
}
