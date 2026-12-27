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
        var target = DeviceProfile(f.peer, alias: "", enabled: true)
        target.access = .init(managed: true)
        state.devices?.profiles.removeAll { $0.id == f.peer }
        state.devices?.profiles.append(target)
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
        state.devices?.profiles[index].enabled = false
        state.devices?.profiles[index].enabled = true
        #expect(state.editFolders?[project] == nil)
        #expect(state.editRevisions?[project] != reduced?.revision)
        #expect(throws: (any Error).self) { try remote.validate(in: restoredWithoutTarget(restored, index), workspace: workspace) }
    }

    private func restoredWithoutTarget(_ state: ServerState, _ index: Int) -> ServerState {
        var result = state
        result.devices?.profiles.remove(at: index)
        return result
    }
}
