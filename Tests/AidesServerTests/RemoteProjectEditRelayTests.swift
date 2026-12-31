import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct RemoteProjectEditRelayTests {
    private let access = ProjectEditAccess(mode: .direct, recursive: true, exclusions: ["private"])

    func registerPeer(_ f: OperationFixture) async throws -> WorkspaceSession {
        try await f.registerResourceHost()
        let state = await f.service.store.snapshot()
        let workspace = try #require(state.workspaceID)
        let digest = try #require(state.tokenOwners.first(where: { $0.value == f.peer })?.key)
        return WorkspaceSession(workspace: workspace, device: f.peer, credential: digest)
    }

    func bind(_ f: OperationFixture, _ peer: WorkspaceSession) async throws -> ProjectEditGrant {
        let store = f.service.store
        let area = try #require(f.project.areaID)
        let request: [String: CJ] = [
            "op": .string("start"), "purpose": .string("projectEditFolder"), "target": .id(f.peer),
            "project": .id(f.project.id), "area": .id(area), "access": try .encoding(access)
        ]
        let selected = try await ChatProjection.$projectEditEnabled.withValue(true) {
            await #expect(throws: (any Error).self) { try await f.chooseResource(request, device: f.owner) }
            _ = try await store.deviceEditCall(.inventory(peer.workspace, [], []), caller: peer)
            let ticket = try await f.chooseResource(request, device: f.owner).identifier("id")
            let select: [String: CJ] = ["op": .string("selectRemote"), "id": .id(ticket), "name": .string("Project")]
            await #expect(throws: (any Error).self) { try await f.chooseResource(select, device: f.owner) }
            try await WorkspaceSession.$current.withValue(peer) {
                let list = try await f.chooseResource(["op": .string("list")])
                #expect(list["items"]?.list.first?["id"] == .id(ticket))
                await #expect(throws: (any Error).self) { try await f.selectResource(ticket, f.folder, device: f.peer) }
                let bad = select.merging(["name": CJ.string("folder/file")]) { _, new in new }
                await #expect(throws: (any Error).self) { try await f.chooseResource(bad) }
                let ready = try await f.chooseResource(select)
                #expect(ready["name"] == .string("Project"))
                #expect(ready["path"] == nil && ready["parent"] == nil)
                await #expect(throws: (any Error).self) { try await f.chooseResource(select) }
            }
            return ticket
        }
        let change = ProjectEditFolderChange(area: area, target: f.peer, previous: nil, ticket: selected, access: access)
        let bound = try await f.service.setProjectEditFolder(f.project.id, change: change, device: f.owner)
        #expect(bound.available && bound.binding?.target == f.peer)
        await #expect(throws: (any Error).self) {
            try await f.service.setProjectEditFolder(f.project.id, change: change, device: f.owner)
        }
        let grant = try #require(await store.snapshot().editFolders?[f.project.id])
        #expect(grant.remoteSelection == selected)
        return grant
    }

    @Test func callerTargetAndHostRemainSeparateThroughAdmissionAndOneUseDelivery() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let peer = try await registerPeer(f)
        let grant = try await bind(f, peer)
        let third = try await f.service.pair(code: f.service.host.createInvite(), name: "Peer")
        let requester = WorkspaceSession(workspace: peer.workspace, device: third.deviceID,
                                          credential: Host.digest(third.token))
        let store = f.service.store
        let input = NewMessage(text: "Please edit docs/A.md.", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, targetDevice: f.peer, requestID: UUID())
        _ = try await ChatProjection.$projectEditEnabled.withValue(true) {
            try await f.service.message(in: f.chat.id, input: input, deviceID: third.deviceID)
        }
        try await f.restoreSealedEdit(.files(.modify, ["docs/A.md"]))
        let claim = try #require(try await store.claimQueuedReply())
        let state = await store.snapshot()
        let request = try #require(state.context.requests[claim.run.id])
        let intent = try #require(request.editIntent)
        #expect(request.deviceTurn?.host == f.owner && intent.target == f.peer && intent.device == third.deviceID)
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: f.service.host.directory))
        let item = UUID(), fingerprint = String(repeating: "a", count: 64)
        let pending = Task {
            try await WorkspaceSession.$current.withValue(requester) {
                try await gateway.sendRemoteEdit(grant: grant, device: third.deviceID, store: store,
                                                  payload: Data("test".utf8)) { live, id, seal in
                    _ = try intent.validate(request: request, run: claim.run, state: live,
                                            workspace: gateway.registry.workspace)
                    guard (id == nil && seal == nil) || (id == item && seal == fingerprint) else { throw ProjectIO.changed }
                }
            }
        }
        defer { pending.cancel() }
        let selection = try #require(grant.remoteSelection)
        let poll = RemoteEditCall.inventory(peer.workspace, [selection], [selection])
        guard case .job(let job) = try await f.service.remoteEditDevice(poll, caller: peer) else {
            Issue.record("Expected a pending job")
            return
        }
        #expect(job.requester == third.deviceID && job.binding.target == f.peer)
        #expect(try await store.nextDeviceEdit(peer) == nil)
        let permit = RemoteEditCall.permit(job.id, item, fingerprint)
        await #expect(throws: (any Error).self) { try await store.deviceEditCall(permit, caller: requester) }
        await #expect(throws: (any Error).self) {
            try await store.deviceEditCall(.permit(job.id, UUID(), fingerprint), caller: peer)
        }
        #expect(try await store.deviceEditCall(permit, caller: peer) == .authorized(job.id, item, fingerprint))
        await #expect(throws: (any Error).self) { try await store.deviceEditCall(permit, caller: peer) }
        let data = Data([7, 1, 2])
        let result = RemoteEditCall.deliver(job.id, data)
        #expect(try await store.deviceEditCall(result, caller: peer) == .accepted(job.id))
        #expect(try await pending.value == data)
        await #expect(throws: (any Error).self) { try await store.deviceEditCall(result, caller: peer) }

        let file = ProjectEditFile(id: item, operation: UUID(), order: 1, kind: .modify, name: "docs/A.md",
            destination: nil, status: .unknown, reason: nil, added: nil, removed: nil, undone: false,
            canUndo: false, canRedo: false, expires: nil, action: .apply)
        let summary = ProjectEditResults(run: claim.run.id, chat: f.chat.id, area: grant.area, project: f.project.id,
            target: f.peer, binding: grant.binding.revision, revision: 2, files: [file], reviews: [])
        let before = await store.snapshot().app.revision
        try await store.recordRemoteEdits(summary, grant: grant, device: f.owner)
        try await store.recordRemoteEdits(summary, grant: grant, device: f.peer)
        #expect(await store.snapshot().app.revision == before + 1)
        try ProjectEditJournal.access(directory: f.service.host.directory, workspace: peer.workspace, create: false) { journal in
            let data = try #require(try journal.readData("remote-edit-receipts.index"))
            #expect(!String(decoding: data, as: UTF8.self).contains("A.md"))
            try journal.purgeRemoteEditIndex(now: .now.addingTimeInterval(86_401))
            let after = try #require(try journal.readData("remote-edit-receipts.index"))
            #expect(!String(decoding: after, as: UTF8.self).contains(item.uuidString))
        }
    }

    @Test func unavailableInventoryAndRevocationDoNotResurrectOrRedirectAJob() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let peer = try await registerPeer(f)
        let grant = try await bind(f, peer)
        let selection = try #require(grant.remoteSelection)
        let store = f.service.store
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: f.service.host.directory))
        _ = try await store.deviceEditCall(.inventory(peer.workspace, [selection], []), caller: peer)
        let unavailable = try await f.service.projectEditFolder(f.project.id, device: f.owner)
        #expect(!unavailable.available)
        await #expect(throws: (any Error).self) {
            try await gateway.sendRemoteEdit(grant: grant, device: f.owner, store: store, payload: Data()) { _, _, _ in }
        }
        let inventory = RemoteEditCall.inventory(peer.workspace, [selection], [selection])
        _ = try await store.deviceEditCall(inventory, caller: peer)
        let pending = Task {
            try await gateway.sendRemoteEdit(grant: grant, device: f.owner, store: store, payload: Data()) { _, _, _ in }
        }
        defer { pending.cancel() }
        guard case .job(let job) = try await f.service.remoteEditDevice(inventory, caller: peer) else {
            Issue.record("Expected a pending job")
            return
        }
        _ = try await f.service.setProjectEditFolder(f.project.id, change: .init(area: grant.area, target: f.peer,
            previous: grant.binding.revision, ticket: nil, access: nil, remove: true), device: f.owner)
        await #expect(throws: (any Error).self) {
            try await store.deviceEditCall(.permit(job.id, UUID(), String(repeating: "a", count: 64)), caller: peer)
        }
        await #expect(throws: (any Error).self) {
            try await store.deviceEditCall(.deliver(job.id, Data()), caller: peer)
        }
        #expect(try await store.deviceEditCall(inventory, caller: peer) == .revoked([selection]))
        pending.cancel()
        await #expect(throws: (any Error).self) { try await pending.value }
        #expect(try Data(contentsOf: f.folder.appending(path: "check.sh")).count > 0)
    }

    @Test func chatFolderAndProjectSelectionAreIndependentAcrossReconnect() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let peer = try await registerPeer(f)
        let project = try await bind(f, peer)
        let selection = try #require(project.remoteSelection)
        let before = await f.service.store.snapshot()
        let profile = try #require(before.devices?.profiles.first { $0.id == peer.device })
        #expect(profile.grant == nil)
        let folder = FolderGrant(version: profile.folderRevision, workspace: peer.workspace, device: peer.device,
                                 area: f.chat.areaID, project: f.chat.projectID, label: "Shared", listing: [])
        var publish = DeviceCall(.access, workspace: peer.workspace)
        publish.edit = .init(.publishFolder, target: peer.device, revision: profile.folderRevision,
                             chat: f.chat, folder: folder)
        let board = try await f.service.deviceCall(publish, device: peer.device).board
        let linked = try #require(board.profiles.first { $0.id == peer.device })
        #expect(linked.grant == folder)
        var clear = DeviceCall(.access, workspace: peer.workspace)
        clear.edit = .init(.clearFolder, target: peer.device, revision: linked.folderRevision)
        _ = try await f.service.deviceCall(clear, device: f.owner)
        await #expect(throws: (any Error).self) { try await f.service.deviceCall(publish, device: peer.device) }
        var reconnect = DeviceCall(.register, workspace: peer.workspace)
        reconnect.profile = linked
        let reconnected = try await f.service.deviceCall(reconnect, device: peer.device)
        let current = try #require(reconnected.board.profiles.first { $0.id == peer.device })
        #expect(current.grant == nil && current.folderRevision != linked.folderRevision)
        let store = f.service.store
        let inventory = RemoteEditCall.inventory(peer.workspace, [selection], [selection])
        #expect(try await store.deviceEditCall(inventory, caller: peer) == nil)
        let active = try await f.service.projectEditFolder(f.project.id, device: f.owner)
        #expect(active.binding == project.binding && active.available)
    }

    @Test func newlyPairedDeviceWithSameNameCannotAdoptProjectSelection() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let peer = try await registerPeer(f)
        let project = try await bind(f, peer)
        let selection = try #require(project.remoteSelection)
        let inventory = RemoteEditCall.inventory(peer.workspace, [selection], [selection])
        _ = try await f.service.revoke(peer.device, deviceID: f.owner)
        let store = f.service.store
        await #expect(throws: (any Error).self) { try await store.deviceEditCall(inventory, caller: peer) }

        let paired = try await f.service.pair(code: f.service.host.createInvite(), name: "Peer")
        let replacement = WorkspaceSession(workspace: peer.workspace, device: paired.deviceID,
                                           credential: Host.digest(paired.token))
        var register = DeviceCall(.register, workspace: peer.workspace)
        register.profile = DeviceProfile(paired.deviceID, alias: "Paired")
        _ = try await f.service.deviceCall(register, device: paired.deviceID)
        #expect(try await store.deviceEditCall(inventory, caller: replacement) == .revoked([selection]))
        let state = await store.snapshot()
        #expect(state.editFolders?[project.project] == nil)
        #expect(state.editRevisions?[project.project] != project.binding.revision)
        #expect(!state.context.remoteEdits.available(paired.deviceID, selection: selection, state: state))
        let replay = ProjectEditFolderChange(area: project.area, target: paired.deviceID,
                                             previous: nil, ticket: selection, access: project.binding.access)
        await #expect(throws: (any Error).self) {
            try await f.service.setProjectEditFolder(project.project, change: replay, device: f.owner)
        }
    }

    @Test func credentialChangeDoesNotTransferAnInFlightPermitOrReceipt() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let peer = try await registerPeer(f)
        let grant = try await bind(f, peer)
        let selection = try #require(grant.remoteSelection)
        let store = f.service.store
        let original = await store.snapshot()
        let relay = original.context.remoteEdits
        let job = RemoteEditJob(id: UUID(), workspace: peer.workspace, area: grant.area, project: grant.project,
                                requester: f.owner, selection: selection, binding: grant.binding, payload: Data())
        try relay.submit(job, state: original) { _, _, _ in }
        defer { relay.discard(job.id) }
        #expect(try await store.nextDeviceEdit(peer) == .job(job))

        let rotated = WorkspaceSession(workspace: peer.workspace, device: peer.device,
                                       credential: Host.digest(Host.token()))
        try await store.update { state in
            state.tokenOwners[peer.credential] = nil
            state.tokenOwners[rotated.credential] = rotated.device
        }
        let live = await store.snapshot()
        #expect(throws: (any Error).self) { try relay.validateReceiver(job.id, state: live) }
        let poll = RemoteEditCall.inventory(peer.workspace, [selection], [selection])
        #expect(try await store.deviceEditCall(poll, caller: rotated) == nil)
        let permit = RemoteEditCall.permit(job.id, UUID(), String(repeating: "a", count: 64))
        for caller in [peer, rotated] {
            await #expect(throws: (any Error).self) { try await store.deviceEditCall(permit, caller: caller) }
            await #expect(throws: (any Error).self) {
                try await store.deviceEditCall(.deliver(job.id, Data()), caller: caller)
            }
        }
        #expect(try relay.result(job.id) == nil)
    }
}
