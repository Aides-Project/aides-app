import Foundation
import Testing
@testable import AidesServer

struct GroupH04pumpTests {
    private actor Probe {
        var accounts = [HostAccount]()
        var pruned = 0
        var started = [UUID]()
        var finished = [UUID]()
        var states = [String]()

        func assign(_ accounts: [HostAccount]) { self.accounts = accounts }
        func prune() { pruned += 1 }
        func status(_ value: String) { states.append(value) }
        func consume(_ account: HostAccount) async throws {
            started.append(account.generation)
            defer { finished.append(account.generation) }
            try await Task.sleep(for: .seconds(30))
        }
    }

    private func account(_ workspace: UUID, _ platform: String, connection: UUID = UUID(),
                         expires: Int? = nil) throws -> HostAccount {
        let row: [String:Any] = [
            "workspace": workspace.uuidString, "entry": platform, "declaration": platform,
            "id": connection.uuidString, "owner": UUID().uuidString, "subject":"12345678",
            "installation": UUID().uuidString, "generation": UUID().uuidString,
            "privateNetwork": false, "permissions":["bot.receive"], "method":"token",
            "expiresAt": expires as Any, "name":"Fixture",
            "origin": platform == "telegram" ? "https://api.telegram.org" : "https://discord.com"
        ]
        return try JSONDecoder().decode(HostAccount.self, from: JSONSerialization.data(withJSONObject: row))
    }

    private func wait(_ predicate: () async -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(5)
        while !(await predicate()) {
            if .now >= end { Issue.record("Timed out waiting for a receiver transition"); return }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func liveRotationAndRevocation() async throws {
        let workspace = UUID()
        let account = try account(workspace, "telegram")
        let rotated = try self.account(workspace, "telegram", connection: account.id)
        let discord = try self.account(workspace, "discord")
        let pump = BotPump(), probe = Probe()
        let (writes, signal) = AsyncStream<Void>.makeStream()
        await probe.assign([account, account, discord])
        let loop = Task {
            await pump.run(writes: writes, active: { await probe.accounts },
                           prune: { await probe.prune() }, consume: { try await probe.consume($0) })
        }
        defer { loop.cancel() }
        try await wait { await probe.started.count == 2 }
        #expect(await probe.pruned == 1)
        await probe.assign([rotated, discord])
        for _ in 0..<100 { signal.yield(()) }
        try await wait { await probe.started.count == 3 }
        #expect(await probe.finished == [account.generation])
        #expect(await probe.started.last == rotated.generation)
        await probe.assign([discord])
        signal.yield(())
        try await wait { await probe.finished.count == 2 }
        #expect(await probe.finished.last == rotated.generation)
        loop.cancel()
        await loop.value
        #expect(await probe.finished.last == discord.generation)
        #expect(await probe.started.count == 3)
    }

    @Test func quietExpiryAndRestart() async throws {
        let workspace = UUID()
        let first = try account(workspace, "discord")
        let second = try account(workspace, "discord")
        let expired = try account(workspace, "telegram", expires: 1)
        let pump = BotPump(), probe = Probe()
        for iteration in 1...2 {
            let (writes, signal) = AsyncStream<Void>.makeStream()
            await probe.assign([first, second, expired])
            let loop = Task {
                await pump.run(writes: writes, active: { await probe.accounts },
                               prune: { await probe.prune() }, sweep: .milliseconds(200),
                               consume: { try await probe.consume($0) })
            }
            defer { loop.cancel() }
            let initial = await probe.pruned
            try await wait { await probe.pruned >= initial + 2 }
            #expect(await probe.started.count == iteration - 1)
            await probe.assign([first])
            try await wait { await probe.started.count == iteration }
            signal.finish()
            await loop.value
            #expect(await probe.finished.count == iteration)
        }
    }

    @Test func conflictAndPermanentRefusalStop() async throws {
        for (failure, expected) in [(BotPumpFailure.conflict, "conflict"), (.paused, "paused"),
                                    (.retry(seconds: .max), "paused")] {
            let probe = Probe()
            try await BotPump.connect(status: { await probe.status($0) }) { throw failure }
            #expect(await probe.states == ["connecting", expected])
        }
    }

    @Test func retryAfterIsCancellable() async throws {
        let probe = Probe()
        let loop = Task {
            try await BotPump.connect(status: { await probe.status($0) }) {
                throw BotPumpFailure.retry(seconds: 60)
            }
        }
        defer { loop.cancel() }
        try await wait { await probe.states.last == "offline" }
        loop.cancel()
        await #expect(throws: CancellationError.self) { try await loop.value }
        #expect(await probe.states == ["connecting", "offline"])
    }

    @Test func timeoutReconnectsWithoutSpinning() async throws {
        let probe = Probe()
        let start = ContinuousClock.now
        try await BotPump.connect(status: { await probe.status($0) }) {
            if await probe.states.count == 1 { throw URLError(.timedOut) }
            throw BotPumpFailure.conflict
        }
        #expect(start.duration(to: .now) >= .seconds(2))
        #expect(await probe.states == ["connecting", "offline", "connecting", "conflict"])
    }
}
