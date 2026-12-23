import AidesCore
import Foundation
import Synchronization
import Vapor

/// Only a gateway invocation (or an interactive source selection) can enqueue
/// work. The network surface lets a desktop collect work for *itself* only.
/// Never persist a capability, request body, lease or result. Durable write
/// deduplication and recovery belong to the gateway's dispatch receipt.
actor AppleBroker {
    static let shared = AppleBroker()
    private typealias Instant = ContinuousClock.Instant

    private struct Endpoint: Hashable {
        let store: ObjectIdentifier
        let workspace: UUID
        let device: UUID
    }

    private struct Peer {
        let session: UUID
        let incarnation = UUID()
        var capabilities: AppleCapabilities
        var heartbeat: Instant
    }

    private struct Ticket {
        let invocation: AppleInvocation
        let endpoint: Endpoint
        let incarnation: UUID
        let handoff: Date
        let pageKey: String?
        let validate: @Sendable (ServerState) throws -> Void
        let deadline: Instant
        let expires: Date
        var lease: UUID?
        var checkedUntil: Instant?
        var started = false
        var delivery: AppleResult?

        func interrupted(_ failure: AppleFailure) -> AppleFailure {
            started && invocation.mutation ? .unknown : failure
        }
    }

    private var peers = [Endpoint: Peer]()
    private var pending = [UUID: Ticket]()
    private struct Dispatch: Hashable {
        let store: ObjectIdentifier
        let workspace: UUID
        let operation: UUID
    }
    private var dispatched = [Dispatch: Instant]()
    // A closed View may beat its own read request to the server. Keep only
    // the digest of its exact device, request, page, source and project.
    private var stopped = [String: Instant]()
    private let lifetime: Duration

    init(lifetime: Duration = .seconds(12)) {
        self.lifetime = lifetime
    }

    private func prune() {
        let now = Instant.now
        peers = peers.filter { $0.value.heartbeat.advanced(by: lifetime) > now }
    }

    func devices(in store: StateStore<ServerState>) async -> [AppleDeviceStatus] {
        let state = await store.snapshot()
        guard let workspace = state.workspaceID else { return [] }
        prune()
        return state.app.devices.compactMap { device in
            let endpoint = Endpoint(store: ObjectIdentifier(store), workspace: workspace, device: device.id)
            guard let peer = peers[endpoint] else { return nil }
            return AppleDeviceStatus(device: device.id, capabilities: peer.capabilities)
        }
    }

    func invalidate(store: StateStore<ServerState>, device: UUID) {
        peers = peers.filter { $0.key.store != ObjectIdentifier(store) || $0.key.device != device }
        for (id, ticket) in pending where ticket.endpoint.store == ObjectIdentifier(store) {
            let invocation = ticket.invocation
            if [invocation.origin, invocation.approver, invocation.host, invocation.target].contains(device) {
                pending[id]?.delivery = AppleResult(failure: ticket.interrupted(.revoked))
            }
        }
    }

    /// Snapshot membership and the gateway's live pin at every trust boundary.
    /// There is no actor suspension between a successful check and a claim.
    private func verify(_ ticket: Ticket, in state: ServerState) throws {
        let call = ticket.invocation
        guard ticket.deadline > .now else { throw AppleFailure.timeout }
        if let checked = ticket.checkedUntil, checked <= .now { throw AppleFailure.offline }
        guard state.workspaceID == call.workspace, state.devices?.host == call.host,
              state.context.resourceHandoffFloor == ticket.handoff else { throw AppleFailure.revoked }
        do {
            for device in [call.origin, call.host, call.approver, call.target].compactMap({ $0 }) {
                try state.requireDeviceParticipant(device)
            }
            try ticket.validate(state)
        } catch AppleFailure.cancelled { throw AppleFailure.cancelled }
        catch { throw AppleFailure.revoked }
        guard let peer = peers[ticket.endpoint], peer.incarnation == ticket.incarnation,
              peer.heartbeat.advanced(by: lifetime) > .now else { throw AppleFailure.offline }
        try peer.capabilities.permit(call)
    }

    func stopPage(_ pageKey: String, request: UUID, workspace: UUID, in store: StateStore<ServerState>) throws -> AppleFailure {
        let key = Dispatch(store:ObjectIdentifier(store),workspace:workspace,operation:request)
        let now = Instant.now
        if let (id, ticket) = pending.first(where: {
            $0.value.endpoint.store == key.store && $0.value.endpoint.workspace == workspace &&
                $0.value.invocation.id == request
        }) {
            guard ticket.pageKey == pageKey else { throw AppleFailure.unauthorized }
            // A result already in flight wins. Never replace an effect with
            // a false cancellation. An executing download needs reconciliation.
            if let result = ticket.delivery { return result.failure ?? .unknown }
            let failure = ticket.interrupted(.cancelled)
            pending[id]?.delivery = AppleResult(failure:failure)
            return failure
        }
        if let expiry = dispatched[key], expiry > now { return .unknown }
        stopped = stopped.filter { $0.value > now }
        guard stopped.count < 512 || stopped[pageKey] != nil else { throw AppleFailure.busy }
        stopped[pageKey] = now.advanced(by:.seconds(120))
        return .cancelled
    }

    func execute(_ invocation: AppleInvocation, in store: StateStore<ServerState>, timeout: TimeInterval = AppleInvocation.executionTimeout,
                 pageKey: String? = nil, validate: @escaping @Sendable (ServerState) throws -> Void) async throws -> ComponentJSON {
        guard timeout.isFinite, timeout > 0, timeout <= 300 else { throw AppleFailure.invalid }
        try invocation.checkEnvelope()
        let state = await store.snapshot()
        let endpoint = Endpoint(store: ObjectIdentifier(store), workspace: invocation.workspace, device: invocation.target)
        let key = Dispatch(store: endpoint.store, workspace: invocation.workspace, operation: invocation.id)
        prune()
        guard !Task.isCancelled else { throw AppleFailure.cancelled }
        dispatched = dispatched.filter { $0.value > .now }
        guard dispatched[key] == nil else { throw AppleFailure.conflict }
        if let pageKey, let expiry = stopped[pageKey], expiry > .now { throw AppleFailure.cancelled }
        guard pending.count < 64, pending.values.filter({ $0.endpoint == endpoint }).count < 8,
              dispatched.count < 4096 else { throw AppleFailure.busy }
        guard let peer = peers[endpoint] else { throw AppleFailure.offline }
        let cancelled = Mutex(false)
        let ticket = Ticket(invocation: invocation, endpoint: endpoint, incarnation: peer.incarnation,
                            handoff: state.context.resourceHandoffFloor, pageKey:pageKey, validate: { state in
                                try validate(state)
                                guard !cancelled.withLock({ $0 }) else { throw AppleFailure.cancelled }
                            },
                            deadline: Instant.now.advanced(by: .seconds(timeout)), expires: .now.addingTimeInterval(timeout))
        try verify(ticket, in: state)
        let id = UUID()
        dispatched[key] = ticket.deadline.advanced(by: .seconds(60))
        pending[id] = ticket
        defer { pending[id] = nil }
        return try await withTaskCancellationHandler {
            try await wait(id, in: store)
        } onCancel: {
            // Reject an arriving check even while this actor is servicing another client.
            cancelled.withLock { $0 = true }
        }
    }

    private func wait(_ id: UUID, in store: StateStore<ServerState>) async throws -> ComponentJSON {
        while true {
            // A cancelled wait must also retire the ticket. A started write may
            // already have changed the target, even if no result made it back.
            try? await Task.sleep(for: .milliseconds(150))
            let current = await store.snapshot()
            guard let active = pending[id] else { throw AppleFailure.unknown }
            if Task.isCancelled { throw active.interrupted(.cancelled) }
            do { try verify(active, in: current) }
            catch let error as AppleFailure { throw active.interrupted(error) }
            if let result = active.delivery {
                if let failure = result.failure { throw failure }
                guard let value = result.value else { throw active.interrupted(.invalid) }
                return value
            }
        }
    }

    func receive(_ call: AppleBridgeCall, from device: UUID, in store: StateStore<ServerState>) async throws -> AppleBridgeReply {
        try call.checkEnvelope()
        let state = await store.snapshot()
        try state.requirePairedDevice(device)
        guard state.workspaceID == call.workspace else { throw Abort(.forbidden) }
        let endpoint = Endpoint(store: ObjectIdentifier(store), workspace: call.workspace, device: device)
        prune()

        if call.action == .register, let capabilities = call.capabilities {
            // Even a reconnect using the same client nonce starts a new incarnation.
            peers[endpoint] = Peer(session: call.session, capabilities: capabilities, heartbeat: .now)
            return AppleBridgeReply()
        }
        guard var peer = peers[endpoint], peer.session == call.session else { throw Abort(.conflict) }
        if call.action == .disconnect {
            peers[endpoint] = nil
            return AppleBridgeReply()
        }
        if let capabilities = call.capabilities, capabilities != peer.capabilities {
            // A transient lock, revoked permission or app replacement must not
            // be hidden by a quick second update before the next lease check.
            let previous = peer.capabilities
            for (id, ticket) in pending where ticket.endpoint == endpoint && ticket.incarnation == peer.incarnation {
                let profile = ticket.invocation.profile
                let oldVersion = previous.services.first(where: { $0.profile == profile })?.version
                let newVersion = capabilities.services.first(where: { $0.profile == profile })?.version
                do {
                    guard previous.version == capabilities.version, previous.os == capabilities.os,
                          oldVersion == newVersion else { throw AppleFailure.revoked }
                    try capabilities.permit(ticket.invocation)
                } catch {
                    let failure = error as? AppleFailure ?? .revoked
                    pending[id]?.delivery = AppleResult(failure: ticket.interrupted(failure))
                }
            }
            peer.capabilities = capabilities
        }
        peer.heartbeat = .now
        peers[endpoint] = peer

        if call.action == .poll {
            for (id, ticket) in pending where ticket.endpoint == endpoint && ticket.incarnation == peer.incarnation &&
                    ticket.lease == nil && ticket.delivery == nil {
                do { try verify(ticket, in: state) }
                catch {
                    pending[id]?.delivery = AppleResult(failure: .revoked)
                    continue
                }
                return AppleBridgeReply(ticket: id)
            }
            return AppleBridgeReply()
        }

        guard let id = call.ticket, var ticket = pending[id], ticket.endpoint == endpoint,
              ticket.incarnation == peer.incarnation, ticket.delivery == nil, ticket.lease == call.lease
        else { throw Abort(.conflict) }
        do { try verify(ticket, in: state) }
        catch {
            pending[id]?.delivery = AppleResult(failure: ticket.interrupted(.revoked))
            throw Abort(.conflict)
        }
        switch call.action {
        case .claim:
            let lease = UUID()
            ticket.lease = lease
            ticket.checkedUntil = .now.advanced(by: lifetime)
            pending[id] = ticket
            return AppleBridgeReply(ticket: id, lease: lease, invocation: ticket.invocation, expires: ticket.expires)
        case .check:
            ticket.started = true
            ticket.checkedUntil = .now.advanced(by: lifetime)
            pending[id] = ticket
            return AppleBridgeReply(ticket: id, lease: ticket.lease, expires: ticket.expires)
        case .complete:
            guard let result = call.result, ticket.started || result.failure != nil else { throw Abort(.conflict) }
            if ticket.started, ticket.invocation.mutation, let failure = result.failure,
               [.timeout, .revoked, .offline].contains(failure) {
                pending[id]?.delivery = AppleResult(failure: .unknown)
            } else {
                pending[id]?.delivery = result
            }
            return AppleBridgeReply()
        default:
            throw Abort(.badRequest)
        }
    }
}
