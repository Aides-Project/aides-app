import AidesCore
import Darwin
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditSchemaTests {
    private typealias Store = StateStore<ServerState>

    @Test func firstGrantCommitsItsMinimumReaderVersionAtomicallyAndRevocationKeepsIt() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await f.registerResourceHost()
        // The test runner can use /var. Maintenance correctly refuses a
        // symlink anywhere in its input, including this macOS system alias.
        guard let path = realpath(f.root.path, nil) else { throw ProjectIO.changed }
        defer { free(path) }
        let directory = URL(fileURLWithFileSystemRepresentation: path, isDirectory: true, relativeTo: nil)
            .appending(path: "schema-copy")
        let initial = await f.service.store.snapshot()
        let owner = f.owner, peer = f.peer, project = f.project.id
        let pin = try ComponentFilePin.choose(f.folder, directory: true)
        let workspace = try #require(initial.workspaceID)
        _ = try Store(directory: directory, defaultState: initial)
        let store = try Store(directory: directory, defaultState: ServerState())
        let old = try #require(try Store.readExisting(directory: directory))
        #expect(old.schemaVersion == 8)
        #expect(old.editRevisions == nil && old.editFolders == nil)
        #expect(old.checkFolders?[project] == initial.checkFolders?[project])
        #expect(try ServerState.migrate(old.workspaceSnapshot(), rows: [:]) == nil)
        try await store.auxiliary { _, tx in
            try tx.write("CREATE TRIGGER denyGrant BEFORE INSERT ON state BEGIN SELECT RAISE(ABORT,'fault'); END")
        }
        let grant: @Sendable (inout ServerState) throws -> ProjectEditBinding? = { state in
            let binding = try state.setProjectEditAccess(project: project, device: peer, target: owner,
                previous: nil, root: pin, access: .init(mode: .readOnly, recursive: true), workspace: directory)
            state.revise()
            return binding
        }
        await #expect(throws: (any Error).self) { try await store.update(grant) }
        #expect(try Store.readExisting(directory: directory)?.schemaVersion == 8)
        #expect(await store.snapshot().editFolders == nil)
        try await store.auxiliary { _, tx in try tx.write("DROP TRIGGER denyGrant") }
        let selected = try await store.update(grant)
        let binding = try #require(selected)
        let reopened = try Store(directory: directory, defaultState: ServerState())
        let current = await reopened.snapshot()
        #expect(current.schemaVersion == 9)
        #expect(current.editFolders?[project]?.binding == binding)
        #expect(try HostWorkspace(directory: directory).identity().id == workspace)
        let live = try Policy().editGrant(project: project, device: owner, state: current,
                                          workspace: directory, revision: binding.revision)
        #expect(live.binding.access.mode == .readOnly)
        try await reopened.update { state -> Void in
            try state.setProjectEditAccess(project: project, device: owner, target: owner,
                                           previous: binding.revision, root: nil, access: nil, workspace: directory)
            state.revise()
        }
        let closed = try Store(directory: directory, defaultState: ServerState())
        let revoked = await closed.snapshot()
        #expect(revoked.schemaVersion == 9)
        #expect(revoked.editFolders?[project] == nil)
        #expect(revoked.editRevisions?[project] != nil)
        #expect(revoked.editRevisions?[project] != binding.revision)
        #expect(revoked.checkFolders?[project] == old.checkFolders?[project])
        #expect(try HostWorkspace(directory: directory).identity().id == workspace)
    }

    @Test func olderAndMalformedSnapshotsCannotMintAccess() throws {
        var state = ServerState()
        state.editRevisions = [UUID(): UUID()]
        for version in 2...6 {
            state.schemaVersion = version
            #expect(throws: StorageError.self) {
                _ = try ServerState.migrate(state.workspaceSnapshot(), rows: [:])
            }
        }
        state.schemaVersion = 7
        state.editRevisions = nil
        #expect(throws: StorageError.self) {
            _ = try ServerState.migrate(state.workspaceSnapshot(), rows: [:])
        }
        state.schemaVersion = 8
        #expect(throws: StorageError.self) {
            _ = try ServerState.migrate(state.workspaceSnapshot(), rows: [:])
        }
        state.components.pauseMigrationVersion = 1
        state.editRevisions = [UUID(): UUID()]
        #expect(throws: StorageError.self) {
            _ = try ServerState.migrate(state.workspaceSnapshot(), rows: [:])
        }
        state.schemaVersion = 9
        state.editRevisions = nil
        #expect(throws: StorageError.self) {
            _ = try ServerState.migrate(state.workspaceSnapshot(), rows: [:])
        }
    }
}
