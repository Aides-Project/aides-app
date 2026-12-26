import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupH04CoreReceiverTests {
    @Test func leaseIsExclusiveAndNeverSurvivesHandoff() async throws {
        let scope = GroupH04CoreTests().scope()
        try await BotConsumers.run(scope.key) { first in
            #expect(BotConsumers.owns(scope.key, first))
            await #expect(throws: (any Error).self) {
                try await BotConsumers.run(scope.key) { _ in Issue.record("Second consumer started") }
            }
        }
        let stale = UUID()
        try await BotConsumers.run(scope.key) { lease in
            var ledger = BotLedger()
            var stream = BotStream(key: scope.key, connection: scope.connection, generation: scope.generation, updated: .now)
            stream.status = "ready"
            stream.lease = stale
            ledger.streams[scope.key] = stream
            #expect(!ledger.canSend(scope))
            ledger.streams[scope.key]?.lease = lease
            #expect(ledger.canSend(scope))
            ledger.streams[scope.key]?.status = "conflict"
            #expect(!ledger.canSend(scope))
            #expect(!BotConsumers.owns(scope.key, stale))
        }
    }

    @Test func batchAndCheckpointRestoreTogetherAndResumeOnce() throws {
        let fixture = GroupH04CoreTests()
        let target = fixture.scope()
        var ledger = BotLedger()
        let binding = try fixture.bind(&ledger, to: target, at: fixture.now)
        let stream = BotStream(key: target.key, connection: target.connection, generation: target.generation, updated: .now)
        let now = fixture.now.addingTimeInterval(5)
        let batch = ["13","11","12","11"].map { BotEvent(id: $0, peer: fixture.peer, sentAt: now, command: .deliver("message")) }
        let next = BotCheckpoint(value: "14", gap: false)
        let before = try BotVault.encode(ledger)
        #expect(throws: (any Error).self) {
            try ledger.commit(Array(repeating: batch[0], count: 101), stream: stream, checkpoint: next, now: now)
        }
        #expect(try BotVault.encode(ledger) == before)
        let accepted = try ledger.commit(batch, stream: stream, checkpoint: next, now: now)
        #expect(accepted.map(\.status) == ["received", "received", "received", "duplicate"])
        let persisted = try BotVault.encode(ledger)
        var reopened = try JSONDecoder().decode(BotLedger.self, from: persisted)
        let restored = try #require(reopened.streams[target.key])
        #expect(restored.checkpoint.value == "14")
        #expect(reopened.messages.count == 3)
        let retried = try reopened.commit(batch, stream: restored, checkpoint: next, now: now)
        #expect(retried.allSatisfy { $0.status == "duplicate" })
        let foreign = fixture.scope()
        let other = try reopened.view("inbox", scope: foreign, input: .object([:]), now: now)
        #expect(other["messages"] == .array([]))
        let remove = CJ.object(["binding": .id(binding)])
        #expect(throws: (any Error).self) { try reopened.view("unbind", scope: foreign, input: remove, now: now) }
        let inbox = try reopened.view("inbox", scope: target, input: .object([:]), now: now)
        #expect(inbox["messages"]?.list.count == 3)
        _ = try reopened.view("unbind", scope: target, input: remove, now: now)
        #expect(reopened.messages.isEmpty && reopened.bindings.isEmpty)
    }

    @Test func neverProvidesAgentOrAutomationRoute() {
        for id in ["telegram", "discord"] {
            let routes = BotChannel.routes(profile: id, origin: "fixture")
            #expect(Set(routes.map(\.operation)) == BotChannel.operations)
            for route in routes {
                #expect(route.callers == ["view"])
                #expect(route.scopes == ["bot.receive"])
                #expect(route.uses == [.display])
                #expect(route.inputs.contains("resource"))
            }
        }
    }
}
