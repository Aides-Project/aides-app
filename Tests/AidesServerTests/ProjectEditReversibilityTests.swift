import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditReversibilityTests {
    @Test func oldOneWayGrantsReopenButCannotWriteOrBeReissued() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await f.registerResourceHost()
        let initial = await f.service.store.snapshot()
        let workspace = f.service.host.directory, project = f.project.id
        let root = try ComponentFilePin.choose(f.folder, directory: true)
        var peer = DeviceProfile(f.peer, alias: "", enabled: true)
        peer.access = .init(managed: true)
        for remote in [false, true] {
            let device = remote ? f.owner : f.peer, target = remote ? f.peer : f.owner
            let pin = remote ? ComponentFilePin.remoteSelection(UUID()) : root
            let leaf = remote ? "Remote" : nil
            for kind in [ProjectEditKind.create, .delete] {
                var state = initial
                state.devices?.profiles.removeAll { $0.id == f.peer }
                state.devices?.profiles.append(peer)
                let access = ProjectEditAccess(mode: .direct, recursive: true, operations: [kind])
                #expect(throws: (any Error).self) {
                    try state.setProjectEditAccess(project: project, device: device, target: target, previous: nil,
                        root: pin, access: access, workspace: workspace, selectedLeaf: leaf)
                }
                #expect(state.editRevisions?[project] == nil)
                let valid = ProjectEditAccess(mode: .direct, recursive: true, operations: [.create, .delete])
                let binding = try #require(try state.setProjectEditAccess(project: project, device: device,
                    target: target, previous: nil, root: pin, access: valid, workspace: workspace, selectedLeaf: leaf))
                let base = try #require(state.editFolders?[project])
                let item = ProjectEditItem(id: UUID(), kind: kind, name: "notes.txt", destination: nil,
                    before: kind == .create ? nil : "A", after: kind == .create ? "A" : nil,
                    beforeDigest: kind == .create ? nil : "before", afterDigest: kind == .create ? "after" : nil,
                    beforeBytes: kind == .create ? 0 : 1, afterBytes: kind == .create ? 1 : 0, status: .pending)
                let policy = Policy()
                let rule = try policy.editRule(grant: base, setting: nil, items: [item], risk: .ordinary)
                #expect(rule == (kind == .create ? .routine : .human))

                // Synthesize the original v7 bytes independently of today's grant writer.
                let old = ProjectEditBinding(revision: binding.revision, target: target, folder: binding.folder,
                                             access: access)
                state.editFolders?[project] = ProjectEditGrant(workspace: base.workspace, area: base.area,
                    project: project, grantor: target, requester: device, root: pin, binding: old)
                #expect(try ServerState.migrate(state.workspaceSnapshot(), rows: [:]) == nil)
                var restored = try AppJSON.decoder().decode(ServerState.self, from: AppJSON.encoder().encode(state))
                for requester in [device, target] {
                    let grant = try policy.editGrant(project: project, device: requester, state: restored,
                                                     workspace: workspace, revision: binding.revision)
                    #expect(grant.binding.access == access)
                    #expect(try policy.editRule(grant: grant, setting: nil, items: [item], risk: .ordinary) == .blocked)
                    #expect(try policy.editRule(grant: grant, setting: .init(.full), items: [item], risk: .review) == .blocked)
                }
                try restored.setProjectEditAccess(project: project, device: device, target: target,
                    previous: binding.revision, root: nil, access: nil, workspace: workspace)
                #expect(restored.editFolders?[project] == nil)
                #expect(restored.editRevisions?[project] != binding.revision)
            }
        }
    }

    @Test func pairedExecutorRejectsAOneWayCreationEvenWithALiveIntent() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let path = "new.md"
        let tool = try await ProjectEditToolGatewayTests.Tool(f, directive: .files(.create, ["new.md"]))
        let state = await f.service.store.snapshot()
        let intent = try #require(state.context.requests[tool.claim.run.id]?.editIntent)
        let grant = tool.grant, selection = UUID()
        let directory = f.root.appending(path: grant.workspace.uuidString).appending(path: grant.grantor.uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        let access = ProjectEditAccess(mode: .direct, recursive: true, operations: [.create])
        let binding = ProjectEditBinding(revision: grant.binding.revision, target: grant.grantor,
                                         folder: grant.binding.folder, access: access)
        func disk(_ command: RemoteDiskCommand) throws -> RemoteEditDisk {
            let job = RemoteEditJob(id: UUID(), workspace: grant.workspace, area: grant.area, project: grant.project,
                requester: intent.device, selection: selection, binding: binding, payload: try AppJSON.encoder().encode(command))
            return try RemoteEditDisk(.init(job: job, directory: directory, workspace: grant.workspace, area: grant.area,
                project: grant.project, target: grant.grantor, selection: selection, root: grant.root, access: access))
        }
        let read = try disk(.read(intent, path, true)).perform()
        let vacant = try AppJSON.decoder().decode(RemoteDiskFile.self, from: read)
        let edit = RemoteDiskEdit(input: .init(kind: .create, name: path, text: "test"),
                                  source: vacant.seal, destination: nil)
        let executor = try disk(.prepare(intent, [edit]))
        #expect(throws: (any Error).self) { try executor.perform() }
        #expect(throws: (any Error).self) { try ProjectEditTarget.directoryVacancy(grant: executor.grant, path: "notes") }
        #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: path).path))

        let scope = ProjectEditHistoryScope(run: intent.task, chat: intent.chat, origin: intent.origin,
                                            editable: true, setting: intent.setting, waiting: true)
        let history = RemoteDiskHistory(scope: scope, members: [], action: .summary)
        func reply(_ status: ProjectEditStatus, undo: Bool = false, redo: Bool = false) -> RemoteHistoryReply {
            let file = ProjectEditFile(id: UUID(), operation: UUID(), order: 1, kind: .create, name: path,
                destination: nil, status: status, reason: nil, added: 1, removed: 0, undone: redo,
                canUndo: undo, canRedo: redo, expires: nil, action: .apply)
            let result = ProjectEditResults(run: scope.run, chat: scope.chat, area: grant.area, project: grant.project,
                target: grant.grantor, binding: binding.revision, revision: 1, files: [file], reviews: [])
            return .init(summary: result, detail: nil, automatic: false)
        }
        try history.check(reply(.verified), grant: executor.grant)
        for invalid in [reply(.verified, undo: true), reply(.verified, redo: true), reply(.pending)] {
            #expect(throws: (any Error).self) { try history.check(invalid, grant: executor.grant) }
        }
    }
}
