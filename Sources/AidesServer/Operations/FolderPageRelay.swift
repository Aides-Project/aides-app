import AidesCore
import Foundation
import Vapor

extension Policy {
    /// Resolve the grant from current workspace state at admission, poll,
    /// delivery, readback and once more in the transaction creating a plan.
    func folderPage(_ probe: FolderPageProbe, in state: ServerState) throws -> FolderGrant {
        let query = probe.query
        try state.requireDeviceParticipant(probe.requester)
        try state.requireDeviceParticipant(query.target)
        guard state.workspaceID == query.workspace,
              let chat = state.app.chats.first(where: { $0.id == query.chat && $0.archivedAt == nil }),
              let profile = state.devices?.profiles.first(where: { $0.id == query.target }),
              profile.enabled, let grant = profile.grant, grant.matches(chat), query.matches(grant),
              try state.chatArea(chat.areaID, projectID: chat.projectID) == chat.areaID
        else { throw Abort(.conflict) }
        guard profile.folderPaging == true else { throw Abort(.upgradeRequired) }
        guard profile.online else { throw Abort(.serviceUnavailable) }
        return grant
    }
}

/// Per-service, bounded, in-memory snapshots. Browsing never edits DeviceBoard.
/// The requester supplies no inventory to the planner, only the opaque ID of
/// a reply from the resource device. A separate client cannot spend this ID.
actor FolderPageRelay {
    private struct Request {
        let probe: FolderPageProbe
        let deadline = ContinuousClock.now.advanced(by: .seconds(12))
        var dispatched = false
        var result: FolderPage?
    }
    private struct Snapshot {
        let page: FolderPage
        let expires = ContinuousClock.now.advanced(by: .seconds(180))
    }
    private var pending = [UUID: Request]()
    private var snapshots = [UUID: Snapshot]()

    func browse(_ probe: FolderPageProbe) async throws -> FolderPage {
        guard pending.count < 32, pending.values.filter({ $0.probe.requester == probe.requester }).count < 4
        else { throw Abort(.tooManyRequests) }
        pending[probe.id] = Request(probe: probe)
        defer { pending[probe.id] = nil }
        while let item = pending[probe.id], item.deadline > .now {
            if let result = item.result {
                if probe.rechecking != nil { return result }
                snapshots = snapshots.filter { $0.value.expires > .now }
                guard snapshots.count < 256 else { throw Abort(.tooManyRequests) }
                snapshots[probe.id] = Snapshot(page: result)
                return result
            }
            try await Task.sleep(for: .milliseconds(60))
        }
        throw Abort(.serviceUnavailable)
    }

    func poll(_ target: UUID, state: ServerState) -> [FolderPageProbe]? {
        var probes = [FolderPageProbe]()
        for (id, item) in pending where item.probe.query.target == target && !item.dispatched {
            guard item.deadline > .now, (try? Policy().folderPage(item.probe, in: state)) != nil else {
                pending[id] = nil
                continue
            }
            probes.append(item.probe)
            pending[id]?.dispatched = true
            if probes.count == 4 { break }
        }
        return probes.isEmpty ? nil : probes
    }

    func deliver(_ id: UUID, page: FolderPage?, from device: UUID, state: ServerState) throws {
        guard let item = pending[id], item.deadline > .now, item.dispatched,
              item.result == nil, item.probe.query.target == device else { throw Abort(.forbidden) }
        let grant = try Policy().folderPage(item.probe, in: state)
        guard let page else { pending[id] = nil; return }
        guard page.probe == item.probe, let inventory = page.inventory(for: grant) else { throw Abort(.conflict) }
        try Policy().validateInventory(inventory, workspace: grant.workspace, device: device, in: state)
        pending[id]?.result = page
    }

    func recheck(_ call: DeviceCall, requester: UUID, state: ServerState) async throws -> FolderPage {
        guard let id = call.pageID, let run = call.run, let pin = state.context.requests[run],
              call.page == nil, let action = call.operation, [.read, .rename, .organize].contains(action)
        else { throw Abort(.badRequest) }
        let prior = try snapshot(id, requester: requester)
        let query = prior.probe.query
        guard query.target == call.target, query.generation == call.grant, query.chat == pin.scope.chatID else {
            throw Abort(.conflict)
        }
        let grant = try Policy().folderPage(prior.probe, in: state)
        guard let inventory = prior.inventory(for: grant) else { throw Abort(.conflict) }
        _ = try Policy().steps(call, action: action, grant: inventory)
        let fresh = try await browse(.init(requester: requester, query: query, rechecking: id))
        guard try snapshot(id, requester: requester) == prior,
              fresh.entries == prior.entries, fresh.more == prior.more else { throw Abort(.conflict) }
        return fresh
    }

    private func snapshot(_ id: UUID, requester: UUID) throws -> FolderPage {
        guard let snapshot = snapshots[id], snapshot.expires > .now,
              snapshot.page.probe.requester == requester else { throw Abort(.conflict) }
        return snapshot.page
    }
}
