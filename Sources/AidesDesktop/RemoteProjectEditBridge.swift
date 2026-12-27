import AidesCore
import Foundation

/// This device initiates every exchange over its existing authenticated TLS
/// connection. No listener, background login or alternate local route exists.
@MainActor
final class RemoteProjectEditBridge {
    typealias Scope = RemoteProjectEditVault.Scope
    typealias Send = @MainActor (RemoteEditCall) async throws -> RemoteEditReply
    typealias Execute = @Sendable (RemoteEditDiskRequest, @escaping RemoteProjectEditHelper.Permit) async throws -> Data

    struct Session {
        let scope: Scope
        let revision: UUID
        let enabled: Bool
    }

    private let vault: RemoteProjectEditVault
    private let current: () -> Session?
    private let send: Send
    private let execute: Execute
    private var worker: Task<Void, Never>?
    private var stopped = false
    private var active: UUID?
    private var permitted = Set<UUID>()
    private var recent = [UUID]()

    init(vault: RemoteProjectEditVault = .shared, current: @escaping () -> Session?,
         send: @escaping Send, execute: @escaping Execute = RemoteProjectEditHelper.run) {
        self.vault = vault
        self.current = current
        self.send = send
        self.execute = execute
    }

    func start() {
        guard worker == nil, !stopped else { return }
        worker = Task { [weak self] in
            guard await RemoteProjectEditHelper.available() else { return }
            var delay = 1
            while let self, !self.stopped, !Task.isCancelled {
                do {
                    if self.current() != nil {
                        let worked = try await self.poll()
                        delay = 1
                        if worked { continue }
                    }
                } catch ServerError.response(404, _), ServerError.response(426, _) {
                    return // Unnegotiated servers cannot authorize this capability.
                } catch {
                    delay = min(8, delay * 2)
                }
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }

    func stop() {
        stopped = true
        worker?.cancel()
        worker = nil
        active = nil
        permitted.removeAll()
        recent.removeAll()
    }

    private func check(_ original: Session) throws {
        try Task.checkCancellation()
        guard !stopped, let now = current(), now.scope.workspace == original.scope.workspace,
              now.scope.target == original.scope.target, now.enabled == original.enabled,
              now.revision == original.revision, now.scope.protected == original.scope.protected,
              now.scope.support == original.scope.support else { throw CancellationError() }
    }

    func poll() async throws -> Bool {
        guard !stopped, active == nil, let session = current() else { throw CancellationError() }
        let scope = session.scope
        let inventory = try await vault.inventory(scope, enabled: session.enabled)
        try check(session)
        if !session.enabled && inventory.known.isEmpty { return false }
        let until = ContinuousClock.now + .seconds(8)
        let reply = try await exchange(.inventory(scope.workspace, inventory.known, inventory.available),
                                       session: session)
        try check(session)
        guard .now < until else { throw CancellationError() }
        switch reply {
        case .idle: return false
        case .revoked(let ids):
            try await vault.revoke(ids, from: inventory, scope: scope)
            return true
        case .job(let job):
            guard active == nil, session.enabled, job.workspace == scope.workspace,
                  job.binding.target == scope.target, job.payload.count <= RemoteEditTransfer.limit,
                  !recent.contains(job.id) else { throw ServerError.invalidResponse }
            recent.append(job.id)
            if recent.count > 256 { recent.removeFirst() }
            active = job.id
            defer { active = nil; permitted.removeAll() }
            // A picker may finish during this long poll. Require the saved
            // selection itself, not just the earlier availability snapshot.
            let result = try? await run(job, session: session)
            try check(session)
            let ack = try await exchange(.deliver(job.id, result), session: session)
            try check(session)
            guard ack == .accepted(job.id) else { throw ServerError.invalidResponse }
            return true
        default: throw ServerError.invalidResponse
        }
    }

    private func exchange(_ call: RemoteEditCall, session: Session) async throws -> RemoteEditReply {
        try await RemoteEditTransfer.exchange(call, target: session.scope.target) { part in
            try self.check(session)
            let reply = try await self.send(part)
            try self.check(session)
            return reply
        }
    }

    private func run(_ job: RemoteEditJob, session: Session) async throws -> Data {
        let lease = try await vault.lease(job, scope: session.scope)
        defer { lease.close() }
        try check(session)
        let result = try await execute(lease.request) { [weak self] id, item, seal in
            guard let self, id == job.id, self.active == id, job.binding.access.mode != .readOnly,
                  seal.utf8.count == 64, seal.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  self.permitted.count < ProjectEditBudget.hardItems, self.permitted.insert(item).inserted
            else { throw ServerError.invalidResponse }
            try self.check(session)
            let expires = ContinuousClock.now + .seconds(2)
            let reply = try await self.send(.permit(id, item, seal))
            try self.check(session)
            guard self.active == id, .now < expires, reply == .authorized(id, item, seal)
            else { throw ServerError.invalidResponse }
            return reply
        }
        try check(session)
        return result
    }
}
