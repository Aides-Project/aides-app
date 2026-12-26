import Foundation

/// Only receipt protocol traffic is retried. This scheduler never takes a
/// workspace action or retries a user-approved outgoing message.
enum BotPumpFailure: Error {
    case conflict, paused
    case retry(seconds: Int)
}

actor BotPump {
    // A provider has one stream per bot, even across a connection rotation,
    // package replacement or change of area. Keep the old slot until it exits.
    private struct Worker {
        let account: HostAccount
        let task: Task<Void, Never>
    }
    private var workers = [BotKey:Worker]()
    private var running = false
    private var pruneDue = true

    /// Register the store observer before reading grants to cover a concurrent
    /// bind. Coalesce unrelated writes. The timer also handles absolute expiry
    /// and retention when no clients are online and the store is quiet.
    func run(writes: AsyncStream<Void>,
             active: @Sendable () async throws -> [HostAccount],
             prune: @Sendable () async throws -> Void,
             sweep: Duration = .seconds(60),
             consume: @escaping @Sendable (HostAccount) async throws -> Void) async {
        guard !running, !Task.isCancelled else { return }
        running = true
        defer { running = false }

        let (events, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observer = Task {
            for await _ in writes { wake.yield(()) }
            wake.finish()
        }
        pruneDue = true
        let timer = Task {
            while !Task.isCancelled {
                try await Task.sleep(for: sweep)
                pruneDue = true
                wake.yield(())
            }
        }
        wake.yield(())
        for await _ in events {
            if Task.isCancelled { break }
            do {
                if pruneDue {
                    pruneDue = false
                    try await prune()
                }
                let accounts = try await active()
                try Task.checkCancellation()
                reconcile(accounts, wake: wake, consume: consume)
                try await Task.sleep(for: .milliseconds(150))
            } catch {
                pruneDue = true
                // An unavailable ledger is not evidence of continuing authority.
                for worker in workers.values { worker.task.cancel() }
                if Task.isCancelled { break }
                try? await Task.sleep(for: .seconds(5))
                wake.yield(())
            }
        }
        wake.finish()
        timer.cancel()
        observer.cancel()
        let remaining = workers.values.map(\.task)
        for task in remaining { task.cancel() }
        for task in remaining { await task.value }
        await observer.value
        _ = await timer.result
    }

    private func reconcile(_ accounts: [HostAccount], wake: AsyncStream<Void>.Continuation,
                           consume: @escaping @Sendable (HostAccount) async throws -> Void) {
        let groups = Dictionary(grouping: accounts) {
            BotKey(workspace: $0.workspace, platform: $0.entry, bot: $0.subject)
        }
        let desired = groups.compactMapValues { group -> HostAccount? in
            // Refuse ambiguous connections rather than selecting one by order.
            guard let first = group.first, !first.expired, group.allSatisfy({ $0 == first }) else { return nil }
            return first
        }
        for (key, worker) in workers where desired[key] != worker.account {
            worker.task.cancel()
        }
        for (key, account) in desired where workers[key] == nil {
            let task = Task {
                do {
                    try Task.checkCancellation()
                    try await consume(account)
                } catch {
                    // Failure to obtain or maintain a local lease. Transport
                    // failures are handled separately, inside that lease.
                    try? await Task.sleep(for: .seconds(5))
                }
                workers[key] = nil
                wake.yield(())
            }
            workers[key] = Worker(account: account, task: task)
        }
    }

    /// Remain inside BotChannel's exclusive lease while reconnecting. A
    /// successful receive loop does not return between frames or polls.
    static func connect(status: @Sendable (String) async throws -> Void,
                        receive: @Sendable () async throws -> Void) async throws {
        var failures = 0
        while true {
            try Task.checkCancellation()
            try await status("connecting")
            let started = ContinuousClock.now
            var requested = 0
            do {
                try await receive()
            } catch BotPumpFailure.conflict {
                try await status("conflict")
                return
            } catch BotPumpFailure.paused {
                try await status("paused")
                return
            } catch BotPumpFailure.retry(let seconds) {
                // Do not truncate an unrepresentable or excessive server wait
                // into an earlier retry.
                guard seconds <= 604_800 else {
                    try await status("paused")
                    return
                }
                requested = seconds
            } catch {
                // Do not log transport errors. A provider URL may carry a key.
            }
            try Task.checkCancellation()
            try await status("offline")
            if started.duration(to: .now) >= .seconds(300) { failures = 0 }
            failures = min(failures + 1, 6)
            try await Task.sleep(for: .seconds(max(requested, min(60, 1 << failures))))
        }
    }
}
