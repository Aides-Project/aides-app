import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct DeviceAccessTests {
    @Test func fileNamesRejectDecoratedPathSeparators() {
        for name in ["a/\u{301}b", "a:\u{301}b", ".\u{301}private"] {
            #expect(!FileAction.leaf(name))
        }
        #expect(FileAction.leaf("cafe\u{301}.txt"))
    }

    @Test func independentRightsSurviveHeartbeatRestartAndRevokedEditor() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let third = try await f.service.pair(code: f.service.host.createInvite(), name: "Peer").deviceID
        let original = try await f.advertise()
        let monitoring = try await f.access(.monitorOn, original, by: f.peer)
        #expect(monitoring.access?.monitorEditor == f.peer)
        let grant = try #require(monitoring.systemGrant)
        #expect(!monitoring.enabled && monitoring.systemAvailable)
        let both = try await f.access(.filesOn, original, by: third)
        #expect(both.enabled && both.systemGrant == grant)
        #expect(both.access?.fileEditor == third)
        await #expect(throws: (any Error).self) { try await f.access(.monitorOff, original, by: third) }
        await #expect(throws: (any Error).self) { try await f.access(.monitorOff, both, by: UUID()) }
        await #expect(throws: (any Error).self) { try await f.access(.monitorOff, both, by: third, workspace: UUID()) }
        let heartbeat = try await f.advertise(systemGrant: UUID())
        #expect(heartbeat.enabled && heartbeat.systemGrant == grant && heartbeat.id == f.owner)
        _ = try await f.service.revoke(f.peer, deviceID: third)
        await #expect(throws: (any Error).self) { try await f.access(.monitorOff, both, by: f.peer) }
        let reopened = try await AidesService(host: f.service.host)
        #expect(await reopened.store.snapshot().devices?.profiles.first?.systemGrant == grant)
        let off = try await f.access(.monitorOff, both, by: third)
        #expect(off.systemGrant == nil && off.enabled)
        #expect(try await f.advertise(systemGrant: grant).systemGrant == nil)
        let next = try await f.access(.monitorOn, off, by: f.owner)
        #expect(next.systemGrant != nil && next.systemGrant != grant)
        await #expect(throws: (any Error).self) { try await f.access(.monitorOff, both, by: third) }
    }

    @Test func legacyRevocationCannotBeUndoneByRegistrationAndOfflineNeverRedirects() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let grant = UUID()
        let old = try await f.advertise(systemGrant: grant, legacy: true)
        #expect(old.systemGrant == grant)
        await #expect(throws: (any Error).self) { try await f.access(.filesOn, old, by: f.peer) }
        _ = try await f.access(.monitorOff, old, by: f.peer)
        #expect(try await f.advertise(systemGrant: grant, legacy: true).systemGrant == nil)
        let upgraded = try await f.advertise(systemGrant: grant)
        #expect(upgraded.systemGrant == nil)
        let allowed = try await f.access(.monitorOn, upgraded, by: f.peer)
        try await f.service.store.update { $0.devices?.profiles[0].lastSeen = .distantPast }
        await #expect(throws: (any Error).self) { try await f.access(.filesOn, allowed, by: f.peer) }
        await #expect(throws: (any Error).self) { try await f.access(.requestFolder, allowed, by: f.peer, chat: f.chat) }
        let removed = try await f.access(.monitorOff, allowed, by: f.peer)
        #expect(!removed.online && removed.systemGrant == nil)
        await #expect(throws: (any Error).self) { try await f.access(.monitorOn, removed, by: f.peer) }
        _ = try await f.service.revoke(f.owner, deviceID: f.peer)
        _ = try await f.service.pair(code: f.service.host.createInvite(), name: "Host")
        await #expect(throws: (any Error).self) { try await f.access(.monitorOn, removed, by: f.peer) }
    }

    @Test func targetAloneSharesSelectionAndThirdDeviceCanClearIt() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let third = try await f.service.pair(code: f.service.host.createInvite(), name: "Peer").deviceID
        let initial = try await f.advertise()
        let waiting = try await f.access(.requestFolder, initial, by: f.peer, chat: f.chat)
        #expect(waiting.access?.pending?.requester == f.peer && !waiting.enabled)
        let folder = try await f.selection(waiting)
        await #expect(throws: (any Error).self) {
            try await f.access(.publishFolder, waiting, by: third, chat: f.chat, folder: folder)
        }
        await #expect(throws: (any Error).self) {
            try await f.access(.requestFolder, waiting, by: third, chat: f.chat)
        }
        await #expect(throws: (any Error).self) {
            try await f.access(.publishFolder, waiting, by: f.owner, chat: f.chat,
                               folder: f.selection(waiting, name: "/tmp/private"))
        }
        await #expect(throws: (any Error).self) {
            try await f.access(.publishFolder, waiting, by: f.owner, chat: f.chat, folder: folder, path: "private")
        }
        let selected = try await f.access(.publishFolder, waiting, by: f.owner, chat: f.chat, folder: folder)
        #expect(selected.access?.pending == nil && selected.grant == folder && selected.enabled)
        #expect(selected.access?.fileEditor == f.peer)
        let request = NewMessage(text: "List files", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil)
        _ = try await f.service.message(in: f.chat.id, input: request, deviceID: f.peer)
        var plan = DeviceCall(.plan, workspace: folder.workspace)
        plan.target = f.owner
        plan.operation = .list
        plan.run = await f.service.store.snapshot().runs.last?.id
        plan.grant = folder.version
        let proposal = try await f.service.deviceCall(plan, device: f.peer)
        let ticket = try #require(proposal.board.tickets.last)
        let cleared = try await f.access(.clearFolder, selected, by: third)
        #expect(cleared.enabled && cleared.grant == nil)
        #expect(await f.service.store.snapshot().devices?.tickets.last?.status == .denied)
        var approve = DeviceCall(.decide, workspace: folder.workspace)
        approve.decision = .init(id: ticket.id, fingerprint: ticket.fingerprint, sequence: ticket.sequence, approve: true)
        await #expect(throws: (any Error).self) { try await f.service.deviceCall(approve, device: third) }
        await #expect(throws: (any Error).self) { try await f.service.deviceCall(plan, device: f.peer) }
        await #expect(throws: (any Error).self) {
            try await f.access(.publishFolder, cleared, by: f.owner, chat: f.chat, folder: folder)
        }
        #expect(try await f.advertise(folder: folder).grant == nil)
    }

    @Test(arguments: ["cancelled", "expired", "revoked", "scope"])
    func waitingSelectionCannotOutliveItsAuthority(_ reason: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let initial = try await f.advertise()
        let waiting = try await f.access(.requestFolder, initial, by: f.peer, chat: f.chat)
        let folder = try await f.selection(waiting)
        switch reason {
        case "cancelled": _ = try await f.access(.cancelFolder, waiting, by: f.owner)
        case "expired":
            let expired = FolderRequest(requester: f.peer, chat: f.chat, expires: .distantPast)
            try await f.service.store.update { $0.devices?.profiles[0].access?.pending = expired }
        case "scope": try await f.service.store.update { $0.app.chats[0].areaID = nil }
        default: _ = try await f.service.revoke(f.peer, deviceID: f.owner)
        }
        await #expect(throws: (any Error).self) {
            try await f.access(.publishFolder, waiting, by: f.owner, chat: f.chat, folder: folder)
        }
        let after = try await f.service.deviceCall(.init(.poll, workspace: folder.workspace), device: f.owner)
        #expect(after.board.profiles.first?.access?.pending == nil && after.board.profiles.first?.grant == nil)
    }
}

private extension OperationFixture {
    func advertise(systemGrant: UUID? = nil, legacy: Bool = false, folder: FolderGrant? = nil) async throws -> DeviceProfile {
        let workspace = try #require(await service.store.snapshot().workspaceID)
        var call = DeviceCall(.register, workspace: workspace)
        call.profile = .init(owner, alias: "Mac", enabled: folder != nil, grant: folder)
        call.profile?.systemGrant = systemGrant
        call.accessVersion = legacy ? nil : 1
        let reply = try await service.deviceCall(call, device: owner)
        return try #require(reply.board.profiles.first)
    }

    func selection(_ profile: DeviceProfile, name: String = "Folder") async throws -> FolderGrant {
        let workspace = try #require(await service.store.snapshot().workspaceID)
        return FolderGrant(version: try #require(profile.access?.fileVersion), workspace: workspace,
                           device: profile.id, area: chat.areaID, project: chat.projectID, label: name, listing: [])
    }

    func access(_ action: DeviceAccessEdit.Action, _ profile: DeviceProfile, by device: UUID,
                workspace: UUID? = nil, chat: Chat? = nil, folder: FolderGrant? = nil,
                path: String? = nil) async throws -> DeviceProfile {
        let id = try #require(await service.store.snapshot().workspaceID)
        let current = try #require(profile.access)
        var call = DeviceCall(.access, workspace: workspace ?? id)
        call.edit = DeviceAccessEdit(action, target: profile.id,
            revision: action.monitoring ? current.monitorVersion : current.fileVersion, chat: chat, folder: folder)
        call.source = path
        let decoded = try AppJSON.decoder().decode(DeviceCall.self, from: AppJSON.encoder().encode(call))
        let reply = try await service.deviceCall(decoded, device: device)
        return try #require(reply.board.profiles.first { $0.id == profile.id })
    }
}
