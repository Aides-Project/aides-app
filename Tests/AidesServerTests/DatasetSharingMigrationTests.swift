import Foundation
import Testing
@testable import AidesCore
@testable import AidesServer

struct DatasetSharingMigrationTests {
    private typealias Store = StateStore<ServerState>

    private func fixture() -> ServerState {
        let workspace = UUID(), user = PairedDevice(name: "Owner")
        let source = Area(name: "Work", icon: .folder, sortOrder: 0)
        let target = Area(name: "Travel", icon: .book, sortOrder: 1)
        var old = ServerState()
        old.schemaVersion = 5
        old.workspaceID = workspace
        old.workspaceSourceKey = nil
        old.app.areas = [source, target]
        old.app.devices = [user]
        old.app.revision = 28
        old.contextRevision = 12
        var binding = ComponentBinding(area: source.id, component: "ledger", kind: .connector, entry: "ledger")
        binding.eligible = false
        binding.enabled = false
        old.bindings = [binding]
        old.components.settings[binding.id] = .object(["outbound": .bool(false)])
        var dataset = ComponentDataset(area: source.id, name: "Ledger", definition: .object([:]))
        dataset.revision = 9
        dataset.records = ["rows": [.object(["amount": .string("private-amount")])]]
        old.components.datasets[dataset.id] = dataset
        old.components.shares = [
            UUID(): .object(["area": .id(source.id), "target": .id(target.id), "dataset": .id(dataset.id),
                             "fields": .array([.string("amount")]), "grantor": .id(user.id),
                             "expires": .int(4_000_000_000), "collection": .string("rows"), "purpose": .string("area-preview")]),
            UUID(): .object(["revoked": .bool(true), "expires": .int(1), "grantor": .id(UUID())])
        ]
        old.legacy.fields["history"] = .string("retained")
        var note = ContextNote(scope: .area(source.id), value: "Private")
        note.eligible = false
        old.context.notes[note.id] = note
        var chat = Chat(title: "Example", role: .task, areaID: source.id)
        let input = Message("Prior question", role: .user)
        var run = Run(chatID: chat.id, input: input, modelID: nil)
        run.status = .completed
        let ref = ArtifactRef(id: UUID(), revision: 1)
        let message = Message("Prior answer", role: .assistant, id: run.id, presentation: .init(blocks: [
            .init(id: "file", kind: "file", fallback: "Document", artifact: ref)
        ]))
        chat.messages = [input, message]
        old.app.chats = [chat]
        old.runs = [run]
        let blob = UUID()
        old.artifacts[blob] = ArtifactRecord(blobID: blob, ref: ref, workspaceID: workspace, chatID: chat.id,
            messageID: message.id, areaID: source.id, projectID: nil, format: .text, byteCount: 1,
            sha256: LocalImport.digest(Data("x".utf8)), createdAt: .now, source: .generated, expiresAt: nil)
        return old
    }

    private func rows(_ store: Store) async throws -> [[Data]] {
        try await store.inspect { _, tx in
            [
                try tx.rows("SELECT payload FROM state"),
                try tx.rows("SELECT payload FROM migration_backup"),
                try tx.rows("SELECT key||hex(payload) FROM context_v1 ORDER BY key"),
                try tx.rows("SELECT payload FROM sync_v1_head")
            ]
        }
    }

    @Test func migrationIsAtomicAndPreservesV5DataAndAuthority() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let old = fixture()
        let seed = try Store(directory: root, defaultState: old)
        // An earlier migration may already have left a snapshot. Fail after
        // the main state write, while SQLite is installing private rows.
        try await seed.auxiliary { _, tx in
            try tx.write("CREATE TABLE migration_backup AS SELECT id, X'01' AS payload FROM state")
            try tx.write("CREATE TRIGGER fail AFTER INSERT ON context_v1 BEGIN SELECT RAISE(ABORT,'fault'); END")
        }
        let before = try await rows(seed)
        #expect(before[2].count == 2)
        let inspected = try #require(try Store.readExisting(directory: root))
        #expect(inspected.schemaVersion == ServerState.currentSchema)
        #expect(inspected.components.shares == nil && inspected.legacy.fields["components.shares"] != nil)
        #expect(try await rows(seed) == before)
        #expect(throws: StorageError.self) { _ = try Store(directory: root, defaultState: ServerState()) }
        #expect(try await rows(seed) == before)
        try await seed.auxiliary { _, tx in try tx.write("DROP TRIGGER fail") }
        let upgraded = try Store(directory: root, defaultState: ServerState())
        let after = try await rows(upgraded)
        #expect(after[1] == before[0])
        #expect(after[2] == before[2] && after[3] == before[3])
        let state = await upgraded.snapshot()
        #expect(state.schemaVersion == ServerState.currentSchema)
        #expect(state.workspaceID == old.workspaceID && state.contextRevision == old.contextRevision)
        #expect(state.app.revision == old.app.revision && state.app.areas.map(\.id) == old.app.areas.map(\.id))
        #expect(state.workspaceSourceKey?.count == 32 && state.handoffs == nil)
        #expect(state.components.shares == nil)
        #expect(state.legacy.fields["history"]?.hasContent == true)
        let archived = try #require(state.legacy.fields["components.shares"])
        let bytes = try AppJSON.encoder().encode(archived)
        #expect(try AppJSON.decoder().decode([UUID:CJ].self, from: bytes) == old.components.shares)
        #expect(!String(decoding: bytes, as: UTF8.self).contains("private-amount"))
        let original = try #require(old.components.datasets.values.first)
        let dataset = try #require(state.components.datasets[original.id])
        #expect(state.components.datasets.count == 1 && dataset.revision == original.revision)
        #expect(dataset.area == original.area && dataset.records == original.records)
        #expect(state.components.settings == old.components.settings)
        #expect(state.bindings?.first?.id == old.bindings?.first?.id)
        #expect(state.bindings?.first?.eligible == false && state.bindings?.first?.enabled == false)
        #expect(state.context.notes.values.first?.eligible == false)
        #expect(state.runs.first?.authority == .historic && state.runs.first?.approvedCloud == false)
        #expect(state.runs.first?.handoffID == nil && state.context.requests.isEmpty)
        #expect(state.artifacts.count == 1 && state.app.chats.first?.messages.last?.presentation != nil)
        let reopened = try Store(directory: root, defaultState: ServerState())
        #expect(try await rows(reopened) == after)
        #expect(await reopened.snapshot().workspaceSourceKey == state.workspaceSourceKey)
    }

    @Test func olderSnapshotsCannotSupplyNewAuthorityOrOverwriteAnArchive() throws {
        var old = fixture()
        let injected = Data(repeating: 1, count: 32)
        old.workspaceSourceKey = injected
        old.handoffs = AreaHandoffStore()
        let migrated = try #require(try ServerState.migrate(old.workspaceSnapshot(), rows: old.workspaceRows()))
        let result = try AppJSON.decoder().decode(ServerState.self, from: migrated)
        #expect(result.workspaceSourceKey != injected && result.handoffs == nil)
        #expect(try ServerState.migrate(migrated, rows: [:]) == nil)
        old.legacy.fields["components.shares"] = .string("must survive")
        #expect(throws: StorageError.self) {
            _ = try ServerState.migrate(old.workspaceSnapshot(), rows: old.workspaceRows())
        }
        old.components.shares = nil
        old.runs[0].handoffID = UUID()
        #expect(throws: StorageError.self) {
            _ = try ServerState.migrate(old.workspaceSnapshot(), rows: old.workspaceRows())
        }
    }
}
