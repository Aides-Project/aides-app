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

    @Test func registrationCannotSetOrReplaceHostGenerationsSelectionOrRequest() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let workspace = try #require(await f.service.store.snapshot().workspaceID)
        let third = try await f.service.pair(code: f.service.host.createInvite(), name: "Peer").deviceID
        var claimed = DeviceProfile(f.owner, alias: "Mac")
        claimed.folderRequest = FolderRequest(requester: third, chat: f.chat)
        claimed.grant = try await f.selection(claimed)
        let initial = try await f.advertise(claimed)
        #expect(initial.online && initial.samplingID != claimed.samplingID)
        #expect(initial.folderRevision != claimed.folderRevision)
        #expect(initial.folderRequest == nil && initial.grant == nil)

        let pending = try await f.editFolder(.requestFolder, initial, by: f.peer, chat: f.chat)
        #expect(pending.folderRevision != initial.folderRevision)
        #expect(pending.samplingID == initial.samplingID)
        let ignored = try await f.advertise(claimed)
        #expect(ignored.folderRequest?.requester == f.peer && ignored.grant == nil)
        #expect(ignored.folderRevision == pending.folderRevision && ignored.samplingID == initial.samplingID)
        await #expect(throws: (any Error).self) {
            try await f.editFolder(.cancelFolder, initial, by: third)
        }
        let selected = try await f.editFolder(.publishFolder, pending, by: f.owner, chat: f.chat,
                                              folder: f.selection(pending))
        let heartbeat = try await f.advertise()
        #expect(heartbeat.grant == selected.grant && heartbeat.folderRequest == nil)
        #expect(heartbeat.folderRevision == selected.folderRevision && heartbeat.samplingID == initial.samplingID)
        _ = try await f.service.revoke(f.peer, deviceID: third)
        await #expect(throws: (any Error).self) { try await f.editFolder(.clearFolder, heartbeat, by: f.peer) }
        await #expect(throws: (any Error).self) {
            try await f.editFolder(.clearFolder, heartbeat, by: third, workspace: UUID())
        }
        let reopened = try await AidesService(host: f.service.host)
        let poll = try await reopened.deviceCall(.init(.poll, workspace: workspace), device: third)
        let restored = try #require(poll.board.profiles.first)
        #expect(restored.samplingID == initial.samplingID && restored.folderRevision == selected.folderRevision)
        #expect(restored.grant == selected.grant && restored.folderRequest == nil)
    }

    @Test func oldRegistrationsCannotRestoreClearedFolderOrRedirectToNewPairing() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let workspace = try #require(await f.service.store.snapshot().workspaceID)
        let initial = try await f.advertise()
        let folder = try await f.selection(initial)
        let selected = try await f.editFolder(.publishFolder, initial, by: f.owner, chat: f.chat, folder: folder)
        let legacy = try legacyHeartbeat(selected, workspace: workspace)
        let waiting = try await f.editFolder(.requestFolder, selected, by: f.peer, chat: f.chat)
        try await f.service.store.update { $0.devices?.profiles[0].lastSeen = .distantPast }
        await #expect(throws: (any Error).self) {
            try await f.editFolder(.publishFolder, waiting, by: f.owner, chat: f.chat, folder: f.selection(waiting))
        }
        let cleared = try await f.editFolder(.clearFolder, waiting, by: f.peer)
        #expect(!cleared.online && cleared.grant == nil && cleared.folderRequest == nil)
        await #expect(throws: (any Error).self) {
            try await f.editFolder(.requestFolder, cleared, by: f.peer, chat: f.chat)
        }
        let heartbeat = try await f.service.deviceCall(legacy, device: f.owner)
        let current = try #require(heartbeat.board.profiles.first)
        #expect(current.online && current.samplingID == initial.samplingID)
        #expect(current.grant == nil && current.folderRequest == nil && current.folderRevision == cleared.folderRevision)
        await #expect(throws: (any Error).self) {
            try await f.editFolder(.publishFolder, waiting, by: f.owner, chat: f.chat, folder: f.selection(waiting))
        }
        _ = try await f.service.revoke(f.owner, deviceID: f.peer)
        let next = try await f.service.pair(code: f.service.host.createInvite(), name: "Host").deviceID
        await #expect(throws: (any Error).self) { try await f.service.deviceCall(legacy, device: next) }
        await #expect(throws: (any Error).self) { try await f.service.deviceCall(legacy, device: f.owner) }
        var replacement = DeviceCall(.register, workspace: workspace)
        replacement.profile = .init(next, alias: "Mac", grant: folder)
        replacement.profile?.samplingID = current.samplingID
        replacement.profile?.folderRevision = current.folderRevision
        let repaired = try #require(try await f.service.deviceCall(replacement, device: next).board.profiles.first)
        #expect(repaired.samplingID != current.samplingID && repaired.folderRevision != current.folderRevision)
        #expect(repaired.grant == nil && repaired.id == next)
    }

    /// Simulate an older app replaying its own prior state over a successful registration.
    private func legacyHeartbeat(_ profile: DeviceProfile, workspace: UUID, enabled: Bool = true) throws -> DeviceCall {
        var json = try #require(JSONSerialization.jsonObject(with: AppJSON.encoder().encode(profile)) as? [String: Any])
        json["enabled"] = enabled
        json["systemGrant"] = UUID().uuidString
        json["access"] = ["managed": true, "fileVersion": profile.folderRevision.uuidString,
                          "monitorVersion": UUID().uuidString] as [String: Any]
        json["samplingID"] = nil
        json["folderRevision"] = nil
        let packet: [String: Any] = ["action": "register", "workspace": workspace.uuidString,
                                     "profile": json, "accessVersion": 1]
        return try AppJSON.decoder().decode(DeviceCall.self, from: JSONSerialization.data(withJSONObject: packet))
    }

    @Test(arguments: [true, false])
    func onlyPersistedLiveSelectionCanBeReusedAfterMigrationAndRestart(_ enabled: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let workspace = try #require(await f.service.store.snapshot().workspaceID)
        let folder = FolderGrant(workspace: workspace, device: f.owner, area: f.chat.areaID,
                                 project: f.chat.projectID, label: "Saved", listing: [])
        let source = DeviceProfile(f.owner, alias: "Mac", grant: folder)
        let decoded = try #require(try legacyHeartbeat(source, workspace: workspace, enabled: enabled).profile)
        // Only the persisted record is authoritative, even when an old client
        // subsequently registers the opposite preference and the same listing.
        try await f.service.store.update { state in
            var board = DeviceBoard()
            board.profiles = [decoded]
            state.devices = board
        }
        let service = try await AidesService(host: f.service.host)
        let stale = try legacyHeartbeat(source, workspace: workspace, enabled: !enabled)
        let registration = try await service.deviceCall(stale, device: f.owner)
        let profile = try #require(registration.board.profiles.first)
        #expect(profile.online && profile.folderRevision == source.folderRevision)
        #expect(profile.samplingID == decoded.samplingID)
        #expect(profile.grant == (enabled ? folder : nil))
        let input = NewMessage(text: "List files", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, targetDevice: f.owner)
        _ = try await service.message(in: f.chat.id, input: input, deviceID: f.peer)
        var plan = DeviceCall(.plan, workspace: workspace)
        plan.target = f.owner
        plan.operation = .list
        plan.run = await service.store.snapshot().runs.last?.id
        plan.grant = folder.version
        if enabled {
            let ticket = try #require(try await service.deviceCall(plan, device: f.peer).board.tickets.last)
            #expect(ticket.status == .pending && ticket.basis.generation == folder.version)
        } else {
            await #expect(throws: (any Error).self) { try await service.deviceCall(plan, device: f.peer) }
            var request = DeviceCall(.access, workspace: workspace)
            request.edit = .init(.requestFolder, target: f.owner, revision: profile.folderRevision, chat: f.chat)
            let waiting = try await service.deviceCall(request, device: f.peer)
            #expect(waiting.board.profiles.first?.folderRequest?.requester == f.peer)
        }
    }

    @Test func targetAloneSharesSelectionAndThirdDeviceCanClearIt() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let third = try await f.service.pair(code: f.service.host.createInvite(), name: "Peer").deviceID
        let initial = try await f.advertise()
        let waiting = try await f.editFolder(.requestFolder, initial, by: f.peer, chat: f.chat)
        #expect(waiting.folderRequest?.requester == f.peer && waiting.grant == nil)
        let folder = try await f.selection(waiting)
        await #expect(throws: (any Error).self) {
            try await f.editFolder(.publishFolder, waiting, by: third, chat: f.chat, folder: folder)
        }
        await #expect(throws: (any Error).self) {
            try await f.editFolder(.requestFolder, waiting, by: third, chat: f.chat)
        }
        await #expect(throws: (any Error).self) {
            try await f.editFolder(.publishFolder, waiting, by: f.owner, chat: f.chat,
                                   folder: f.selection(waiting, name: "/tmp/private"))
        }
        await #expect(throws: (any Error).self) {
            try await f.editFolder(.publishFolder, waiting, by: f.owner, chat: f.chat, folder: folder, path: "private")
        }
        let selected = try await f.editFolder(.publishFolder, waiting, by: f.owner, chat: f.chat, folder: folder)
        #expect(selected.folderRequest == nil && selected.grant == folder && selected.online)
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
        let cleared = try await f.editFolder(.clearFolder, selected, by: third)
        #expect(cleared.grant == nil && cleared.samplingID == selected.samplingID)
        #expect(await f.service.store.snapshot().devices?.tickets.last?.status == .denied)
        var approve = DeviceCall(.decide, workspace: folder.workspace)
        approve.decision = .init(id: ticket.id, fingerprint: ticket.fingerprint, sequence: ticket.sequence, approve: true)
        await #expect(throws: (any Error).self) { try await f.service.deviceCall(approve, device: third) }
        await #expect(throws: (any Error).self) { try await f.service.deviceCall(plan, device: f.peer) }
        await #expect(throws: (any Error).self) {
            try await f.editFolder(.publishFolder, cleared, by: f.owner, chat: f.chat, folder: folder)
        }
        #expect(try await f.advertise(selected).grant == nil)
    }

    @Test(arguments: [false, true])
    func duplicateIdentityCannotSupplyAProfileEvenWhenOnlyOneRowMatchesTheGrant(_ reverse: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let workspace = try #require(await f.service.store.snapshot().workspaceID)
        var registration = DeviceCall(.register, workspace: workspace)
        registration.profile = DeviceProfile(f.owner, alias: "First")
        registration.profile?.folderPaging = true
        let initial = try #require(try await f.service.deviceCall(registration, device: f.owner).board.profiles.first)
        let grant = try await f.selection(initial)
        let shared = try await f.editFolder(.publishFolder, initial, by: f.owner, chat: f.chat, folder: grant)
        let request = NewMessage(text: "List", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, targetDevice: f.owner)
        _ = try await f.service.message(in: f.chat.id, input: request, deviceID: f.peer)
        var state = await f.service.store.snapshot()
        let run = try #require(state.runs.last?.id)
        let pin = try #require(state.context.requests[run])
        let probe = FolderPageProbe(requester: f.peer, query: .init(grant, chat: f.chat.id, offset: 0))
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: f.service.host.directory))
        #expect(try gateway.policy.folderPage(probe, in: state) == grant)
        var plan = DeviceCall(.plan, workspace: workspace)
        plan.run = run
        plan.operation = .list
        plan.target = f.owner
        plan.grant = grant.version
        func apply(_ call: DeviceCall, by device: UUID) throws -> DeviceBoard {
            try gateway.fileAction(call, device: device, local: false, payload: nil, state: &state).board
        }
        let ticket = try #require(try apply(plan, by: f.peer).tickets.first)
        let other = DeviceProfile(f.owner, alias: "Second", version: 2, now: .distantPast)
        state.devices?.profiles = reverse ? [other, shared] : [shared, other]
        let duplicate = try #require(state.devices)
        #expect(duplicate.uniqueProfile(f.owner) == nil)
        #expect(throws: (any Error).self) { try gateway.policy.folderPage(probe, in: state) }
        #expect(throws: (any Error).self) { try gateway.policy.validated(ticket.basis, in: state, board: duplicate) }
        #expect(throws: (any Error).self) { try apply(registration, by: f.owner) }
        var clear = DeviceCall(.access, workspace: workspace)
        clear.edit = .init(.clearFolder, target: f.owner, revision: shared.folderRevision)
        #expect(throws: (any Error).self) { try apply(clear, by: f.peer) }
        let turn = try gateway.policy.resolveTurn(pin, text: "List", selected: f.owner, cloud: false, in: state)
        #expect(turn.grantVersion == nil)
        var cancel = DeviceCall(.cancel, workspace: workspace)
        cancel.decision = .init(id: ticket.id, fingerprint: ticket.fingerprint, sequence: ticket.sequence, approve: false)
        #expect(try apply(cancel, by: f.peer).tickets.first?.status == .denied)
        #expect(throws: (any Error).self) { try apply(plan, by: f.peer) }
    }

    @Test(arguments: [false, true])
    func rebindingSameFolderCannotReviveDispatchOrUnreadPreview(_ delivered: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let workspace = try #require(await f.service.store.snapshot().workspaceID)
        let initial = try await f.advertise()
        let resource = UUID()
        let bytes = Data("Synthetic".utf8)
        let item = FileEntry("Test.txt", stamp: LocalImport.digest(bytes))
        func binding(_ profile: DeviceProfile) -> FolderGrant {
            FolderGrant(id: resource, version: profile.folderRevision, workspace: workspace,
                        device: f.owner, area: f.chat.areaID, project: f.chat.projectID, label: "Same", listing: [item])
        }
        let selected = try await f.editFolder(.publishFolder, initial, by: f.owner, chat: f.chat, folder: binding(initial))
        let request = NewMessage(text: "Read", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil)
        _ = try await f.service.message(in: f.chat.id, input: request, deviceID: f.peer)
        var plan = DeviceCall(.plan, workspace: workspace)
        plan.target = f.owner
        plan.operation = .read
        plan.run = await f.service.store.snapshot().runs.last?.id
        plan.grant = selected.grant?.version
        plan.source = item.name
        let pending = try #require(try await f.service.deviceCall(plan, device: f.peer).board.tickets.last)
        func step(_ action: DeviceCall.Action, _ ticket: FileTicket) -> DeviceCall {
            var call = DeviceCall(action, workspace: workspace)
            call.decision = .init(id: ticket.id, fingerprint: ticket.fingerprint, sequence: ticket.sequence, approve: true)
            call.dispatch = ticket.dispatch
            call.index = ticket.outcomes.firstIndex(of: .ready)
            return call
        }
        let approval = try await f.service.deviceCall(step(.decide, pending), device: f.peer)
        let approved = try #require(approval.board.tickets.last)
        let claim = try await f.service.deviceCall(step(.claim, approved), device: f.owner)
        let active = try #require(claim.board.tickets.last)
        _ = try await f.service.deviceCall(step(.check, active), device: f.owner)
        var receipt = step(.receipt, active)
        receipt.data = bytes
        receipt.digest = LocalImport.digest(bytes)
        receipt.outcome = .done
        if delivered {
            let result = try await f.service.deviceCall(receipt, device: f.owner)
            let verified = try #require(result.board.tickets.last)
            #expect(verified.status == .verified)
            try await f.service.store.update { $0.devices?.profiles[0].lastSeen = .distantPast }
            await #expect(throws: (any Error).self) { try await f.service.deviceCall(step(.view, verified), device: f.peer) }
        } else {
            try await f.service.store.update { $0.devices?.profiles[0].lastSeen = .distantPast }
            await #expect(throws: (any Error).self) { try await f.service.deviceCall(step(.check, active), device: f.owner) }
            await #expect(throws: (any Error).self) { try await f.service.deviceCall(receipt, device: f.owner) }
        }
        let cleared = try await f.editFolder(.clearFolder, selected, by: f.peer)
        _ = try await f.advertise()
        let rebound = try await f.editFolder(.publishFolder, cleared, by: f.owner, chat: f.chat, folder: binding(cleared))
        #expect(rebound.grant?.id == resource && rebound.grant?.version != selected.grant?.version)
        let ticket = try #require(await f.service.store.snapshot().devices?.tickets.last)
        if delivered {
            #expect(ticket.status == .verified)
            await #expect(throws: (any Error).self) { try await f.service.deviceCall(step(.view, ticket), device: f.peer) }
        } else {
            #expect(ticket.status == .unknown)
            await #expect(throws: (any Error).self) { try await f.service.deviceCall(step(.check, active), device: f.owner) }
            await #expect(throws: (any Error).self) { try await f.service.deviceCall(receipt, device: f.owner) }
        }
    }

    @Test(arguments: ["cancelled", "expired", "revoked", "scope"])
    func waitingSelectionCannotOutliveItsAuthority(_ reason: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let initial = try await f.advertise()
        let waiting = try await f.editFolder(.requestFolder, initial, by: f.peer, chat: f.chat)
        let folder = try await f.selection(waiting)
        switch reason {
        case "cancelled": _ = try await f.editFolder(.cancelFolder, waiting, by: f.owner)
        case "expired":
            let expired = FolderRequest(requester: f.peer, chat: f.chat, expires: .distantPast)
            try await f.service.store.update { $0.devices?.profiles[0].folderRequest = expired }
        case "scope": try await f.service.store.update { $0.app.chats[0].areaID = nil }
        default: _ = try await f.service.revoke(f.peer, deviceID: f.owner)
        }
        await #expect(throws: (any Error).self) {
            try await f.editFolder(.publishFolder, waiting, by: f.owner, chat: f.chat, folder: folder)
        }
        let after = try await f.service.deviceCall(.init(.poll, workspace: folder.workspace), device: f.owner)
        #expect(after.board.profiles.first?.folderRequest == nil && after.board.profiles.first?.grant == nil)
    }
}

private extension OperationFixture {
    func advertise(_ profile: DeviceProfile? = nil) async throws -> DeviceProfile {
        let workspace = try #require(await service.store.snapshot().workspaceID)
        var call = DeviceCall(.register, workspace: workspace)
        call.profile = profile ?? DeviceProfile(owner, alias: "Mac")
        let reply = try await service.deviceCall(call, device: owner)
        return try #require(reply.board.profiles.first { $0.id == owner })
    }
}

extension OperationFixture {
    func selection(_ profile: DeviceProfile, name: String = "Folder") async throws -> FolderGrant {
        let workspace = try #require(await service.store.snapshot().workspaceID)
        return FolderGrant(version: profile.folderRevision, workspace: workspace,
                           device: profile.id, area: chat.areaID, project: chat.projectID, label: name, listing: [])
    }

    func editFolder(_ action: DeviceFolderEdit.Action, _ profile: DeviceProfile, by device: UUID,
                    workspace: UUID? = nil, chat: Chat? = nil, folder: FolderGrant? = nil,
                    path: String? = nil) async throws -> DeviceProfile {
        let id = try #require(await service.store.snapshot().workspaceID)
        var call = DeviceCall(.access, workspace: workspace ?? id)
        call.edit = DeviceFolderEdit(action, target: profile.id, revision: profile.folderRevision,
                                     chat: chat, folder: folder)
        call.source = path
        let decoded = try AppJSON.decoder().decode(DeviceCall.self, from: AppJSON.encoder().encode(call))
        let reply = try await service.deviceCall(decoded, device: device)
        return try #require(reply.board.profiles.first { $0.id == profile.id })
    }
}
