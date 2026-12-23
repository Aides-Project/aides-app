import AidesCore
import Foundation

/// A desktop only consumes offers on its existing authenticated workspace
/// connection. No listener, helper process or secondary credential is created.
@MainActor
final class AppleDesktopBridge {
    enum TransportFailure: Error { case incompatible, staleSession }
    typealias Transport = @MainActor (AppleBridgeCall) async throws -> AppleBridgeReply
    private let workspace: UUID
    private let device: UUID
    private let registry: AppleServiceRegistry
    private let connected: @MainActor () -> Bool
    private let send: Transport
    private var worker: Task<Void, Never>?
    private var session: UUID?
    private var lastReport: ContinuousClock.Instant?
    private var lastInteraction: AppleSession?
    private var work: [UUID: Task<Void, Never>] = [:]
    private var started = Set<UUID>()
    private var stopped = false

    init(workspace: UUID, device: UUID, registry: AppleServiceRegistry,
         connected: @escaping @MainActor () -> Bool, send: @escaping Transport) {
        self.workspace = workspace
        self.device = device
        self.registry = registry
        self.connected = connected
        self.send = send
    }

    func start() {
        guard worker == nil, !stopped else { return }
        worker = Task { [weak self] in
            var delay = 1
            while let self, !self.stopped, !Task.isCancelled {
                do {
                    let claimed = try await self.poll()
                    delay = 1
                    if claimed { continue }
                } catch TransportFailure.incompatible {
                    // Legacy servers do not expose this capability.
                    self.stop()
                    return
                } catch {
                    self.reset()
                    delay = min(8, delay * 2)
                }
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }

    private func suspend() {
        work.values.forEach { $0.cancel() }
        work.removeAll()
        started.removeAll()
        registry.suspend()
    }

    private func reset() {
        let previous = session
        session = nil
        lastReport = nil
        lastInteraction = nil
        suspend()
        if let previous {
            // Best effort using only the original connection lease. On
            // invalidation the server's short session expiry is authoritative.
            let request = AppleBridgeCall(.disconnect, workspace: workspace, session: previous)
            Task { [send] in _ = try? await send(request) }
        }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        worker?.cancel()
        worker = nil
        registry.disconnect()
        reset()
    }

    private func requireConnected(_ id: UUID) throws {
        try Task.checkCancellation()
        guard !stopped, session == id, connected() else { throw AppleFailure.revoked }
    }

    private func exchange(_ call: AppleBridgeCall) async throws -> AppleBridgeReply {
        try requireConnected(call.session)
        let reply = try await send(call)
        try requireConnected(call.session)
        return reply
    }

    /// Refresh on a console transition, after each invocation, and periodically
    /// for changes made directly in macOS Settings. The live adapter still
    /// checks permissions again before every request.
    func poll() async throws -> Bool {
        guard !stopped, connected() else {
            if session != nil { reset() }
            return false
        }
        let register = session == nil
        let id = session ?? UUID()
        session = id
        var report: AppleCapabilities?
        if lastInteraction == .interactive, registry.interaction != .interactive { suspend() }
        if lastInteraction != registry.interaction ||
            (lastReport?.duration(to: .now) ?? .seconds(10)) >= .seconds(10) {
            report = try await registry.capabilities()
            lastInteraction = report?.session
            lastReport = .now
        }
        if register {
            _ = try await exchange(.init(.register, workspace: workspace, session: id, capabilities: report))
            report = nil
        }
        let reply = try await exchange(.init(.poll, workspace: workspace, session: id, capabilities: report))
        guard let ticket = reply.ticket, work.count < 8, work[ticket] == nil else { return false }
        let claim: AppleBridgeReply
        do {
            claim = try await exchange(.init(.claim, workspace: workspace, session: id, ticket: ticket))
        } catch TransportFailure.staleSession {
            // A single ticket can be retired between offer and claim. Leave
            // unrelated in-flight operations alone. Poll checks the session.
            return false
        }
        guard claim.ticket == ticket, let lease = claim.lease, let invocation = claim.invocation,
              let expires = claim.expires, expires.timeIntervalSinceNow <= 310 else { throw AppleFailure.invalid }
        work[ticket] = Task { [weak self] in
            guard let self, self.session == id else { return }
            defer {
                if self.session == id {
                    self.started.remove(ticket)
                    self.work[ticket] = nil
                    self.lastReport = nil
                }
            }
            await self.execute(invocation, id: id, ticket: ticket, lease: lease, expires: expires)
        }
        return true
    }

    private func check(_ request: AppleBridgeCall, expires: Date) async throws {
        guard let ticket = request.ticket, work[ticket] != nil else { throw AppleFailure.revoked }
        guard expires > .now else { throw AppleFailure.timeout }
        switch registry.interaction {
        case .interactive: break
        case .locked: throw AppleFailure.locked
        case .headless: throw AppleFailure.headless
        }
        do {
            let reply = try await exchange(request)
            guard reply.ticket == request.ticket, reply.lease == request.lease,
                  reply.expires == expires, work[ticket] != nil else { throw AppleFailure.revoked }
            started.insert(ticket)
        } catch {
            throw AppleFailure.revoked
        }
    }

    private func execute(_ invocation: AppleInvocation, id: UUID, ticket: UUID, lease: UUID, expires: Date) async {
        let request = AppleBridgeCall(.check, workspace: workspace, session: id, ticket: ticket, lease: lease)
        let heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(2))
                    guard let self else { return }
                    // Do not mark a write started on the server while the
                    // adapter is still probing access or rejecting a claim.
                    guard self.started.contains(ticket) else { continue }
                    try await self.check(request, expires: expires)
                } catch {
                    if !Task.isCancelled, let self, self.session == id { self.work[ticket]?.cancel() }
                    return
                }
            }
        }
        let deadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, expires.timeIntervalSinceNow)))
            if !Task.isCancelled, let self, self.session == id { self.work[ticket]?.cancel() }
        }
        defer { deadline.cancel() }
        let result = await registry.invoke(invocation, workspace: workspace, device: device, expires: expires) {
            [weak self] in
            guard let self else { throw AppleFailure.revoked }
            try await self.check(request, expires: expires)
        }
        heartbeat.cancel()
        guard !Task.isCancelled, session == id, expires > .now else { return }
        // Losing the acknowledgement must never trigger another execution.
        _ = try? await exchange(.init(.complete, workspace: workspace, session: id,
                                      ticket: ticket, lease: lease, result: result))
    }
}
