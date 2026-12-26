import AidesCore
import Foundation
import os

/// An exclusive process lease supplements the host's workspace file lock.
/// A suspended callback must still present this exact lease after handoff.
enum BotConsumers {
    private static let leases = OSAllocatedUnfairLock(initialState: [BotKey: UUID]())

    static func owns(_ key: BotKey, _ lease: UUID?) -> Bool {
        guard let lease else { return false }
        return leases.withLock { $0[key] == lease }
    }

    static func run(_ key: BotKey, _ body: @Sendable (UUID) async throws -> Void) async throws {
        let lease = UUID()
        try leases.withLock {
            guard $0[key] == nil else { throw ComponentAdapterError.denied }
            $0[key] = lease
        }
        defer { leases.withLock { $0[key] = nil } }
        try await body(lease)
    }
}

extension BotLedger {
    func canSend(_ scope: BotScope) -> Bool {
        guard let stream = streams[scope.key], stream.connection == scope.connection,
              stream.generation == scope.generation, stream.status == "ready" else { return false }
        return BotConsumers.owns(scope.key, stream.lease)
    }

    /// Called once per protocol batch. Supported and ignored entries share
    /// the same transaction boundary, even when there are no supported entries.
    mutating func commit(_ events: [BotEvent], stream: BotStream, checkpoint: BotCheckpoint,
                         now: Date) throws -> [BotReceipt] {
        guard events.count <= 100, (checkpoint.value?.utf8.count ?? 0) <= 4096 else { throw ComponentAdapterError.limit }
        let receipts = try events.map { try accept($0, key: stream.key, now: now) }
        var updated = stream
        updated.checkpoint = .init(value: checkpoint.value, gap: checkpoint.gap || stream.checkpoint.gap)
        updated.updated = now
        streams[stream.key] = updated
        return receipts
    }
}

extension BotChannel {
    static func consume(host: Host, store: StateStore<ServerState>, account: HostAccount,
                        _ body: @Sendable (BotReceiver) async throws -> Void) async throws {
        let key = BotKey(workspace: account.workspace, platform: account.entry, bot: account.subject)
        try await BotConsumers.run(key) { lease in
            let receiver = BotReceiver(host: host, store: store, account: account, key: key, lease: lease)
            try await receiver.check()
            try await body(receiver)
        }
    }
}

struct BotReceiver: Sendable {
    let host: Host
    let store: StateStore<ServerState>
    let account: HostAccount
    fileprivate let key: BotKey
    fileprivate let lease: UUID

    func check() async throws {
        try Task.checkCancellation()
        guard BotConsumers.owns(key, lease),
              try await BotChannel.active(host: host, store: store).contains(account),
              BotConsumers.owns(key, lease) else { throw ComponentAdapterError.denied }
    }

    private func stream(_ ledger: BotLedger) throws -> BotStream {
        try Task.checkCancellation()
        guard BotConsumers.owns(key, lease), ledger.scopes.contains(where: {
            $0.key == key && $0.connection == account.id && $0.generation == account.generation
        }) else { throw ComponentAdapterError.denied }
        if let prior = ledger.streams[key] {
            guard !prior.stopped, prior.connection == account.id, prior.generation == account.generation else {
                throw ComponentAdapterError.denied
            }
            return prior
        }
        return BotStream(key: key, connection: account.id, generation: account.generation, updated: .now)
    }

    private func current() async throws -> BotLedger {
        let state = await store.snapshot()
        var ledger = try BotChannel.read(state, host: host)
        ledger.refresh(in: state, now: .now)
        _ = try stream(ledger)
        return ledger
    }

    func checkpoint() async throws -> BotCheckpoint {
        let ledger = try await current()
        let saved = try stream(ledger)
        return .init(value: saved.checkpoint.value, gap: saved.checkpoint.gap || Date.now.timeIntervalSince(saved.updated) >= 86_400)
    }

    func canAcknowledge(_ event: BotEvent, receipt: BotReceipt) async throws -> Bool {
        let ledger = try await current()
        return ledger.canAcknowledge(event, receipt: receipt, key: key, now: .now)
    }

    func commit(_ events: [BotEvent], checkpoint: BotCheckpoint) async throws -> [BotReceipt] {
        try await BotChannel.update(host: host, store: store, publish: !events.isEmpty || checkpoint.gap) { ledger, _ in
            let prior = try stream(ledger)
            return try ledger.commit(events, stream: prior, checkpoint: checkpoint, now: .now)
        }
    }

    func status(_ status: String, gap: Bool = false) async throws {
        guard ["connecting", "ready", "offline", "paused", "conflict"].contains(status) else {
            throw ComponentAdapterError.denied
        }
        try await BotChannel.update(host: host, store: store) { ledger, _ in
            var row = try stream(ledger)
            let now = Date.now
            let missed = gap || row.checkpoint.gap || now.timeIntervalSince(row.updated) >= BotLedger.retention
            row.updated = now
            row.checkpoint = .init(value: row.checkpoint.value, gap: missed)
            row.lease = lease
            row.status = status
            if row.stopped { row.checkpoint = .init(value: nil, gap: true) }
            ledger.streams[key] = row
        }
    }
}
