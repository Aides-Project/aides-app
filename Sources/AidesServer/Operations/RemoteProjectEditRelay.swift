import AidesCore
import Foundation
import Synchronization
import Vapor

/// One instance per opened store, never encoded. The wire only permits a
/// paired receiver to collect its own jobs. An application restart drops
/// every lease, never queues writes and requires a fresh inventory.
final class RemoteEditRelay: Sendable {
    typealias Check = @Sendable (ServerState, UUID?, String?) throws -> Void

    private struct Inventory {
        let session: WorkspaceSession
        let available: Set<UUID>
        let until: ContinuousClock.Instant
    }

    private struct Request {
        let job: RemoteEditJob
        let session: WorkspaceSession
        let check: Check
        let pickup = ContinuousClock.now + .seconds(6)
        let expires = ContinuousClock.now + .seconds(85)
        var delivered = false
        var source: RemoteEditFragment.Source?
        var offset = 0
        var receiver: RemoteEditFragment.Receiver?
        var responseBytes = 0
        var transferDeadline: ContinuousClock.Instant?
        var receiving: Bool { offset == job.payload.count && receiver == nil }
        var live: Bool {
            expires > .now && (transferDeadline.map { $0 > .now } ?? true)
        }
        var permitted = Set<UUID>()
        var result: Result<Data, ProjectIO>?
    }

    private struct Queue {
        var peers = [UUID: Inventory]()
        var requests = [Request]()

        // Count each whole declared result before accepting its first frame.
        // Partial and final results share the same bounded per-store budget.
        func fits(_ additional: Int) -> Bool {
            (0...RemoteEditFragment.limit).contains(additional) &&
                requests.reduce(additional, { $0 + $1.job.payload.count + $1.responseBytes }) <= 64 << 20
        }
    }

    private let queue = Mutex(Queue())

    func available(_ target: UUID, selection: UUID? = nil, state: ServerState) -> Bool {
        guard let current = queue.withLock({ $0.peers[target] }), current.until > .now,
              (try? current.session.validate(in: state)) != nil,
              (try? state.requireRemoteEditor(target)) != nil else { return false }
        return selection.map { current.available.contains($0) } ?? true
    }

    /// A completed native selection is an immediate availability report. The
    /// next inventory replaces it and can mark a moved folder unavailable.
    func selected(_ selection: UUID, session: WorkspaceSession, state: ServerState) throws {
        try session.validate(in: state)
        try queue.withLock { q in
            guard let peer = q.peers[session.device], peer.until > .now,
                  peer.session == session else { throw Abort(.conflict) }
            q.peers[session.device] = Inventory(session: session, available: peer.available.union([selection]),
                                                  until: peer.until)
        }
    }

    func submit(_ job: RemoteEditJob, state: ServerState, check: @escaping Check) throws {
        guard job.payload.count <= RemoteEditFragment.limit,
              available(job.binding.target, selection: job.selection, state: state) else { throw ProjectIO.unavailable }
        try check(state, nil, nil)
        try queue.withLock { q in
            guard let peer = q.peers[job.binding.target], peer.until > .now,
                  peer.available.contains(job.selection), q.requests.count < 32,
                  q.fits(job.payload.count),
                  !q.requests.contains(where: { $0.job.id == job.id }) else { throw ProjectIO.unavailable }
            try peer.session.validate(in: state)
            q.requests.append(Request(job: job, session: peer.session, check: check))
        }
    }

    func discard(_ id: UUID) {
        queue.withLock { $0.requests.removeAll { $0.job.id == id } }
    }

    func validateReceiver(_ id: UUID, state: ServerState) throws {
        let session = queue.withLock { $0.requests.first { $0.job.id == id }?.session }
        guard let session else { throw ProjectIO.changed }
        try session.validate(in: state)
    }

    func result(_ id: UUID) throws -> Data? {
        try queue.withLock { q in
            guard let request = q.requests.first(where: { $0.job.id == id }) else { throw ProjectIO.changed }
            guard request.live, request.delivered || request.pickup > .now else {
                throw request.permitted.isEmpty ? ProjectIO.unavailable : ProjectIO.uncertain
            }
            return try request.result?.get()
        }
    }

    /// Cleanup is based only on explicit selection IDs in this workspace.
    /// Pending native selections remain valid until consumed, cancelled or
    /// expired. A temporarily offline folder must not cause its key to vanish.
    func inventory(_ session: WorkspaceSession, saved: [UUID], available: [UUID],
                   state: ServerState) throws -> RemoteEditReply? {
        guard saved.count <= 1024, available.count <= saved.count,
              Set(saved).count == saved.count, Set(available).isSubset(of: saved) else { throw Abort(.badRequest) }
        let target = session.device
        let active = (state.editFolders ?? [:]).values.compactMap { grant in
            grant.grantor == target && grant.workspace == session.workspace ? grant.remoteSelection : nil
        }
        let pending = state.context.resourceChoices.values.filter {
            $0.purpose == "projectEditFolder" && $0.target == target && $0.workspace == session.workspace &&
                $0.expires > .now && ["pending", "ready"].contains($0.status)
        }.map(\.id)
        let retained = Set(active + pending)
        let revoked = saved.filter { !retained.contains($0) }
        let reachable = (try? state.requireRemoteEditor(target)) != nil
        queue.withLock { q in
            q.peers = q.peers.filter { $0.value.until > .now }
            q.peers[target] = reachable ? Inventory(session: session, available: retained.intersection(available),
                                                     until: .now + .seconds(12)) : nil
        }
        if !revoked.isEmpty { return .revoked(revoked) }
        return reachable ? nil : .idle
    }

    /// Only the store actor calls these methods. Never run an authority
    /// check while holding the relay lock. The check can inspect this relay.
    func next(_ session: WorkspaceSession, state: ServerState) throws -> RemoteEditReply? {
        guard let request = queue.withLock({ q in
            q.requests.first { $0.session == session && !$0.delivered && $0.result == nil }
        }) else { return nil }
        do {
            guard request.pickup > .now, available(session.device, selection: request.job.selection, state: state)
            else { throw ProjectIO.unavailable }
            try request.check(state, nil, nil)
        } catch {
            discard(request.job.id)
            throw error
        }
        let bytes = request.job.payload
        let source = bytes.count > RemoteEditFragment.size
            ? try RemoteEditFragment.Source(job: request.job.id, data: bytes) : nil
        return try queue.withLock { q in
            guard let i = q.requests.firstIndex(where: { $0.job.id == request.job.id }),
                  !q.requests[i].delivered else { throw ProjectIO.changed }
            q.requests[i].delivered = true
            if let source {
                let first = try source.fragment(at: 0)
                q.requests[i].source = source
                q.requests[i].offset = first.bytes.count
                q.requests[i].transferDeadline = .now + .seconds(8)
                return .start(request.job.replacingPayload(Data()), first)
            }
            q.requests[i].offset = bytes.count
            return .job(request.job)
        }
    }

    private func authorizeFrame(_ session: WorkspaceSession, job: UUID, state: ServerState) throws {
        let check: Check = try queue.withLock { q in
            guard let request = q.requests.first(where: { $0.job.id == job }),
                  request.session == session, request.delivered, request.result == nil, request.live
            else { throw Abort(.conflict) }
            return request.check
        }
        try check(state, nil, nil)
    }

    func fetch(_ session: WorkspaceSession, job: UUID, offset: Int, state: ServerState) throws -> RemoteEditReply {
        try authorizeFrame(session, job: job, state: state)
        return try queue.withLock { q in
            guard let i = q.requests.firstIndex(where: { $0.job.id == job }),
                  q.requests[i].live, q.requests[i].offset == offset, let source = q.requests[i].source
            else { throw Abort(.conflict) }
            let part = try source.fragment(at: offset)
            q.requests[i].offset += part.bytes.count
            if q.requests[i].offset == part.total {
                q.requests[i].source = nil
                q.requests[i].transferDeadline = nil
            }
            return .fragment(part)
        }
    }

    func upload(_ session: WorkspaceSession, part: RemoteEditFragment, state: ServerState) throws -> RemoteEditReply {
        try authorizeFrame(session, job: part.job, state: state)
        return try queue.withLock { q in
            guard let i = q.requests.firstIndex(where: { $0.job.id == part.job }),
                  q.requests[i].live, q.requests[i].source == nil else { throw Abort(.conflict) }
            if q.requests[i].receiver == nil {
                guard q.fits(part.total) else { throw Abort(.conflict) }
                q.requests[i].receiver = try RemoteEditFragment.Receiver(part, job: part.job)
                q.requests[i].responseBytes = part.total
            } else if let data = try q.requests[i].receiver?.append(part) {
                q.requests[i].receiver = nil
                q.requests[i].transferDeadline = nil
                q.requests[i].result = .success(data)
                return .accepted(part.job)
            }
            q.requests[i].transferDeadline = .now + .seconds(8)
            return .progress(part.job, part.offset + part.bytes.count)
        }
    }

    func receive(_ session: WorkspaceSession, job: UUID, item: UUID?, fingerprint: String?,
                 data: Data?, state: ServerState) throws -> RemoteEditReply {
        guard let request = queue.withLock({ q in q.requests.first { $0.job.id == job } }),
              request.session == session, request.delivered, request.result == nil,
              request.live, request.receiving, (data?.count ?? 0) <= RemoteEditFragment.size else { throw Abort(.conflict) }
        if let item {
            guard let fingerprint, fingerprint.utf8.count == 64, fingerprint.allSatisfy(\.isHexDigit),
                  request.permitted.count < ProjectEditBudget.hardItems,
                  !request.permitted.contains(item) else { throw Abort(.conflict) }
        }
        try request.check(state, item, fingerprint)
        return try queue.withLock { q in
            guard let i = q.requests.firstIndex(where: { $0.job.id == job }),
                  q.requests[i].result == nil, q.requests[i].receiving, q.requests[i].live else { throw Abort(.conflict) }
            if let item, let fingerprint {
                guard q.requests[i].permitted.insert(item).inserted else { throw Abort(.conflict) }
                return .authorized(job, item, fingerprint)
            }
            if let data {
                guard q.fits(data.count) else { throw Abort(.conflict) }
                q.requests[i].responseBytes = data.count
                q.requests[i].result = .success(data)
            } else {
                q.requests[i].result = .failure(request.permitted.isEmpty ? .changed : .uncertain)
            }
            return .accepted(job)
        }
    }
}

extension OperationGateway {
    func sendRemoteEdit(grant: ProjectEditGrant, device: UUID, store: StateStore<ServerState>,
                        payload: Data, validate: @escaping RemoteEditRelay.Check) async throws -> Data {
        guard let selection = grant.remoteSelection,
              await store.storageDirectory.standardizedFileURL == registry.workspace.standardizedFileURL
        else { throw ProjectIO.changed }
        let job = RemoteEditJob(id: UUID(), workspace: grant.workspace, area: grant.area,
                                project: grant.project, requester: device, selection: selection,
                                binding: grant.binding, payload: payload)
        let caller = WorkspaceSession.current
        let check: RemoteEditRelay.Check = { state, item, seal in
            try caller?.validate(in: state)
            let current = try policy.editGrant(project: grant.project, device: device, state: state,
                                               workspace: registry.workspace, revision: grant.binding.revision)
            guard current == grant else { throw ProjectIO.changed }
            try validate(state, item, seal)
        }
        let state = await store.snapshot()
        let relay = state.context.remoteEdits
        try relay.submit(job, state: state, check: check)
        defer { relay.discard(job.id) }
        return try await withTaskCancellationHandler {
            var recheck = ContinuousClock.now
            while true {
                try Task.checkCancellation()
                // A revoked/offline target may send no further frames. Drop its
                // in-memory buffers promptly even without another HTTP call.
                if .now >= recheck {
                    let live = await store.snapshot()
                    try relay.validateReceiver(job.id, state: live)
                    try check(live, nil, nil)
                    recheck = .now + .milliseconds(300)
                }
                if let data = try relay.result(job.id) {
                    try check(await store.snapshot(), nil, nil)
                    return data
                }
                try await Task.sleep(for: .milliseconds(25))
            }
        } onCancel: {
            relay.discard(job.id)
        }
    }
}
