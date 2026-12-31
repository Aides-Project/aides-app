import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct RemoteProjectEditGrantTests {
    @Test func targetAuthoritySurvivesRestartButCannotMoveOrReturnAfterRevocation() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await f.registerResourceHost()
        var state = await f.service.store.snapshot()
        let folder = "Notes"
        let selection = UUID(), workspace = f.service.host.directory
        let project = f.project.id
        let access = ProjectEditAccess(mode: .direct, recursive: true)
        let saved = try state.setProjectEditAccess(project: project, device: f.owner, target: f.peer,
            previous: nil, root: .remoteSelection(selection), access: access, workspace: workspace, selectedLeaf: folder)
        let revision = try #require(saved?.revision)
        let restored = try AppJSON.decoder().decode(ServerState.self, from: AppJSON.encoder().encode(state))
        let remote = try Policy().editGrant(project: project, device: f.owner, state: restored, workspace: workspace)
        #expect(remote.remoteSelection == selection)
        #expect(remote.binding.folder == folder)
        #expect(throws: (any Error).self) { try remote.validateLocalRoot(workspace: workspace) }
        #expect(throws: (any Error).self) { try ProjectEditTarget.list(grant: remote) }
        #expect(throws: (any Error).self) {
            try state.setProjectEditAccess(project: project, device: f.peer, target: f.owner,
                previous: revision, root: nil, access: access, workspace: workspace)
        }
        let reduced = try state.setProjectEditAccess(project: project, device: f.peer, target: f.peer,
            previous: revision, root: nil, access: .init(mode: .ask, recursive: false), workspace: workspace)
        #expect(reduced?.folder == folder)
        #expect(throws: (any Error).self) {
            try state.setProjectEditAccess(project: project, device: f.owner, target: f.peer,
                previous: reduced?.revision, root: nil, access: access, workspace: workspace)
        }
        let index = try #require(state.devices?.profiles.firstIndex { $0.id == f.peer })
        state.devices?.profiles[index].lastSeen = .distantPast
        #expect(throws: ProjectIO.self) {
            try Policy().editGrant(project: project, device: f.owner, state: state, workspace: workspace)
        }
        state.devices?.profiles[index].lastSeen = .now
        let reconnected = try Policy().editGrant(project: project, device: f.owner, state: state, workspace: workspace)
        #expect(reconnected.remoteSelection == selection && reconnected.binding == reduced)

        state.devices?.profiles.remove(at: index)
        #expect(throws: ProjectIO.self) { try remote.validate(in: state, workspace: workspace) }
        state.devices?.profiles.append(DeviceProfile(f.peer, alias: "Paired"))
        #expect(state.editFolders?[project] == nil)
        #expect(state.editRevisions?[project] != reduced?.revision)
        #expect(throws: ProjectIO.self) {
            try Policy().editGrant(project: project, device: f.owner, state: state, workspace: workspace,
                                   revision: reconnected.binding.revision)
        }
    }

    @Test func remoteEditorRequiresOneAuthenticatedNonHostProfile() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await f.registerResourceHost()
        let original = await f.service.store.snapshot()
        try original.requireRemoteEditor(f.peer)
        #expect(throws: ProjectIO.self) { try original.requireRemoteEditor(f.owner) }
        let index = try #require(original.devices?.profiles.firstIndex { $0.id == f.peer })
        var state = original
        state.devices?.profiles[index].verifiedHost = true
        #expect(throws: ProjectIO.self) { try state.requireRemoteEditor(f.peer) }
        state = original
        state.devices?.profiles.append(DeviceProfile(f.peer, alias: "Other"))
        #expect(throws: ProjectIO.self) { try state.requireRemoteEditor(f.peer) }
        state = original
        state.devices?.profiles[index].version = 0
        #expect(throws: ProjectIO.self) { try state.requireRemoteEditor(f.peer, online: false) }
        state = original
        state.tokenOwners = state.tokenOwners.filter { $0.value != f.peer }
        #expect(throws: ProjectIO.self) { try state.requireRemoteEditor(f.peer) }
    }
}
