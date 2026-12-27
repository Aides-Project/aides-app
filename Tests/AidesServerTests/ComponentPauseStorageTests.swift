import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ComponentPauseStorageTests {
    private typealias Store = StateStore<ServerState>

    // No real package, account, invitation or model. The old installation is
    // missing on disk, but its stored grants and operation receipts survive.
    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let area = Area(name: "Synthetic", icon: .book, sortOrder: 0)
        let member = UUID().uuidString
        let epoch = UUID()
        let operation = UUID()
        let host: AidesServer.Host
        let original: ServerState

        init(version: Int) throws {
            host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path,
                                          "AIDES_MODEL_CACHE_DIR": root.appending(path: "models").path])
            var state = ServerState()
            state.schemaVersion = version
            if version == 7 { state.editRevisions = [UUID(): UUID()] }
            state.workspaceID = UUID()
            state.contextRevision = 11
            state.app.revision = 21
            state.app.cloudConnections = []
            state.app.areas = [area]
            state.app.devices = [PairedDevice(name: "One"), PairedDevice(name: "Two")]
            state.components.pausedAreas = [area.id]
            state.components.memberPauses = [area.id: [member: .init(paused: true, epoch: epoch)]]
            let grant = ComponentBinding(area: area.id, component: member, kind: .connector, entry: "read")
            state.bindings = [grant]
            state.components.receipts[operation] = .object(["binding": .id(grant.id), "status": .string("dispatching")])
            original = state
        }

        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }

    @Test(arguments: [5, 6, 7])
    func oldBackupIsFencedOnceBeforeRecoveryAndNotifiesEveryPeer(_ version: Int) async throws {
        let f = try Fixture(version: version)
        defer { f.cleanup() }
        let old = try Store(directory: f.host.directory, defaultState: f.original)
        let before = try await old.inspect { _, tx in try TaskLedger(tx).head().cursor }
        let inspected = try #require(try Store.readExisting(directory: f.host.directory))
        #expect(inspected.components.pausedAreas == [f.area.id])
        #expect(inspected.components.pauseMigrationVersion == nil)
        let service = try await AidesService(host: f.host)
        let current = await service.store.snapshot()
        #expect(current.schemaVersion == (version == 7 ? 9 : 8))
        #expect(current.editRevisions == f.original.editRevisions)
        #expect(current.components.pauseMigrationVersion == 1)
        #expect(current.components.pausedAreas == nil && current.components.memberPauses == nil)
        #expect(current.app.revision == 22 && current.contextRevision == 12)
        #expect(current.bindings?.first?.enabled == false && current.bindings?.first?.version == 1)
        #expect(current.components.receipts[f.operation]?["status"] == .string("unknown"))
        #expect(current.componentMembership.isEmpty)
        let epoch = try #require(current.componentEpoch(f.member, in: f.area.id))
        #expect(epoch != f.epoch)
        for device in f.original.app.devices {
            let page = try await service.changes(after: before, deviceID: device.id, timeout: .zero)
            #expect(!page.reset && page.commits.count == 1)
            #expect(page.commits.first?.invalidate == true && page.revision == 22)
        }
        for _ in 0..<2 {
            let next = try await AidesService(host: f.host)
            let state = await next.store.snapshot()
            #expect(state.app.revision == 22 && state.contextRevision == 12)
            #expect(state.componentEpoch(f.member, in: f.area.id) == epoch)
            #expect(state.bindings?.first?.version == 1 && state.bindings?.first?.enabled == false)
            #expect(state.components.receipts[f.operation]?["status"] == .string("unknown"))
        }
    }

    @Test func failureAfterSnapshotWriteRollsBackPermissionsAndCursorUntilRestart() async throws {
        let f = try Fixture(version: 6)
        defer { f.cleanup() }
        let store = try Store(directory: f.host.directory, defaultState: f.original)
        let cursor = try await store.inspect { _, tx in try TaskLedger(tx).head().cursor }
        try await store.auxiliary { _, tx in
            try tx.write("CREATE TRIGGER rejectPause BEFORE INSERT ON sync_v1_log BEGIN SELECT RAISE(ABORT,'fault'); END")
        }
        let registry = ComponentRegistry(workspace: f.host.directory)
        await #expect(throws: StorageError.self) { try await registry.bootstrap(store) }
        let disk = try #require(try Store.readExisting(directory: f.host.directory))
        for state in [disk, await store.snapshot()] {
            #expect(state.schemaVersion == 6 && state.components.pauseMigrationVersion == nil)
            #expect(state.components.pausedAreas == [f.area.id])
            #expect(state.components.memberPauses?[f.area.id]?[f.member]?.epoch == f.epoch)
            #expect(state.bindings?.first?.version == 0 && state.bindings?.first?.enabled == true)
            #expect(state.components.receipts[f.operation]?["status"] == .string("dispatching"))
            #expect(state.app.revision == 21 && state.contextRevision == 11)
        }
        await #expect(throws: StorageError.self) { _ = try await AidesService(host: f.host) }
        let unchanged = try await store.inspect { _, tx in try TaskLedger(tx).head().cursor }
        #expect(unchanged == cursor)
        try await store.auxiliary { _, tx in try tx.write("DROP TRIGGER rejectPause") }
        let retry = try await AidesService(host: f.host)
        let committed = await retry.store.snapshot()
        #expect(committed.schemaVersion == 8 && committed.components.pauseMigrationVersion == 1)
        #expect(committed.bindings?.first?.enabled == false && committed.bindings?.first?.version == 1)
        #expect(committed.app.revision == 22 && committed.contextRevision == 12)
    }

    @Test func newWorkspaceRejectsOldAndMixedWritesWithoutAdvancingState() async throws {
        let f = try Fixture(version: 6)
        defer { f.cleanup() }
        let brandNew = ServerState.newWorkspace()
        let store = try Store(directory: f.host.directory, defaultState: brandNew)
        try await ComponentRegistry(workspace: f.host.directory).bootstrap(store)
        let before = await store.snapshot()
        #expect(before.app.revision == 0 && before.contextRevision == 0)
        #expect(before.schemaVersion == 8 && before.components.pauseMigrationVersion == 1)
        await #expect(throws: StorageError.self) {
            try await store.update { state in
                state.components.pausedAreas = [f.area.id]
                state.revise()
            }
        }
        await #expect(throws: StorageError.self) {
            try await store.update { $0.components.memberPauses = f.original.components.memberPauses }
        }
        for version in [6, 10] {
            await #expect(throws: StorageError.self) {
                try await store.update { state in
                    state.schemaVersion = version
                    state.components.pauseMigrationVersion = nil
                }
            }
        }
        let after = try #require(try Store.readExisting(directory: f.host.directory))
        #expect(after.workspaceID == before.workspaceID && after.schemaVersion == 8)
        #expect(after.components.pausedAreas == nil && after.components.memberPauses == nil)
        #expect(after.app.revision == 0 && after.contextRevision == 0)
    }

    @Test(arguments: ["pausedAreas", "memberPauses", "pauseMigrationVersion"])
    func inconsistentBackupCannotOpenOrRewriteItsPayload(_ field: String) async throws {
        let f = try Fixture(version: 6)
        defer { f.cleanup() }
        let store = try Store(directory: f.host.directory, defaultState: ServerState.newWorkspace())
        let damaged = try await store.auxiliary { _, tx -> Data in
            let payload = try #require(try tx.rows("SELECT payload FROM state WHERE id=1").first)
            var row = try #require(try JSONSerialization.jsonObject(with: payload) as? [String: Any])
            var components = try #require(row["components"] as? [String: Any])
            if field == "pauseMigrationVersion" { components[field] = 2 }
            else { components[field] = [Any]() }
            row["components"] = components
            let bytes = try JSONSerialization.data(withJSONObject: row)
            try tx.write("UPDATE state SET payload=? WHERE id=1", [.blob(bytes)])
            return bytes
        }
        #expect(throws: StorageError.self) { _ = try Store.readExisting(directory: f.host.directory) }
        await #expect(throws: StorageError.self) { _ = try await AidesService(host: f.host) }
        let after = try await store.inspect { _, tx in try tx.rows("SELECT payload FROM state WHERE id=1").first }
        #expect(after == damaged)
    }
}
