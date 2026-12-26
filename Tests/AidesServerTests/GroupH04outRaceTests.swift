import Foundation
import Testing
@testable import AidesServer

/// The isolated actor models StateStore's serial transaction boundary.
/// All authorization, claim, vault and dedup code is the production code.
private actor BotRaceJournal {
    let vault: BotVault
    var ciphertext: Data?
    private(set) var writes = 0

    init(vault: BotVault) {
        self.vault = vault
    }

    func transact<T: Sendable>(_ body: @Sendable (inout BotLedger) throws -> T) throws -> T {
        var current = try vault.read(ciphertext)
        let result = try body(&current)
        ciphertext = try vault.seal(BotVault.encode(current),initial:ciphertext == nil)
        return result
    }

    func postWithoutReceipt(_ plan: BotOutbox.Intent, at time: Date) throws {
        try transact { ledger in try ledger.outbox.claim(plan,now:time) }
        writes += 1
        // Simulated remote acceptance, then the process disappears before finish().
    }
}

struct GroupH04outRaceTests {
    @Test(arguments:["discord","telegram"])
    func simultaneousApprovalsAndRestart(platform: String) async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:dir) }
        let scope = BotScope(workspace:UUID(), area:UUID(), installation:UUID(), connection:UUID(),
                             generation:UUID(), platform:platform, bot:"997")
        let peer = BotPeer(sender:"1",chat:"1",guild:platform == "discord" ? "10" : nil)
        let now = Date.now
        let person = BotBinding(id:UUID(),scope:scope,peer:peer,since:now,muted:false,consent:true)
        let journal = BotRaceJournal(vault:BotVault(directory:dir,workspace:scope.workspace))
        let plans = try await journal.transact { ledger in
            ledger.bindings[person.id] = person
            let sub = try ledger.outbox.subscribe(person,approval:UUID(),event:.taskFailed,
                fields:"status",template:"status.en",duration:"1d",now:now)
            return try (0..<2).map { _ in
                try ledger.outbox.intent(person,approval:UUID(),subscription:sub.id,event:"task.failed",
                    eventID:"private-event-1",body:"Task failed.",message:nil,now:now)
            }
        }
        let winners = try await withThrowingTaskGroup(of: Int.self) { group in
            for plan in plans {
                group.addTask {
                    do {
                        try await journal.transact { ledger in try ledger.outbox.enqueue(plan,now:now) }
                        try await journal.postWithoutReceipt(plan,at:now)
                        return 1
                    } catch ComponentAdapterError.conflict { return 0 }
                }
            }
            var count = 0
            for try await accepted in group { count += accepted }
            return count
        }
        #expect(winners == 1)
        #expect(await journal.writes == 1)
        let sealed = await journal.ciphertext
        let bytes = try #require(sealed)
        #expect(bytes.range(of:Data("private-event-1".utf8)) == nil)
        var restored = try BotVault(directory:dir,workspace:scope.workspace).read(bytes)
        #expect(restored.outbox.deliveries.count == 1)
        #expect(restored.outbox.deliveries.values.first?.status == .unknown)
        for plan in plans {
            #expect(throws:ComponentAdapterError.conflict) { try restored.outbox.enqueue(plan,now:now) }
        }
        #expect(throws:ComponentAdapterError.unavailable) {
            try BotVault(directory:dir,workspace:UUID()).read(bytes)
        }
    }
}
