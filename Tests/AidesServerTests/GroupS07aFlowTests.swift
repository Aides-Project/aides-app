#if DEBUG
import AidesCore
import Foundation
import Testing
import os
@testable import AidesServer

struct GroupS07aFlowTests {
    @Test func componentRoutesAreDisplayOnly() {
        #expect(GroupS07a.routes.count == 12)
        for route in GroupS07a.routes {
            #expect(route.profile == "discord")
            let widget = route.operation == "status"
            #expect(route.callers == (widget ? ["widget"] : ["view"]))
            #expect(route.methods == ["token"])
            #expect(route.uses == [.display])
            #expect(route.scopes.contains("bot.receive"))
            #expect(route.scopes.contains("bot.send") == !(widget || BotChannel.operations.contains(route.operation)))
        }
    }

    @Test func rebindAndWithdrawAroundTheActualWrite() async throws {
        let now = Date.now
        let peer = BotPeer(sender: "48", chat: "24", guild: "19")
        let scope = BotScope(workspace: UUID(), area: UUID(), installation: UUID(),
                             connection: UUID(), generation: UUID(), platform: "discord", bot: "47")
        let other = BotScope(workspace: scope.workspace, area: UUID(), installation: scope.installation,
                             connection: scope.connection, generation: scope.generation, platform: "discord", bot: "47")
        var ledger = BotLedger()
        func bind(_ area: BotScope, offset: Double) throws -> BotBinding {
            let when = now.addingTimeInterval(offset)
            let (code, _) = try ledger.issue(area, now: when.addingTimeInterval(-1))
            let payload = GroupS07aInteractionTests.payload("bind", options: [
                .object(["type": .int(3), "name": .string("code"), "value": .string(code)]),
                .object(["type": .int(5), "name": .string("notify"), "value": .bool(true)])], now: when)
            let item = try #require(DiscordInteraction(payload, bot: "47", now: now))
            let receipt = try ledger.accept(item.event, key: area.key, now: when)
            #expect(receipt.status == "pending")
            #expect(ledger.bindings.values.allSatisfy { $0.scope != area })
            let proposal = try #require(ledger.proposals.keys.first)
            let binding = try ledger.confirm(proposal, scope: area, peer: peer, consent: true, now: when)
            return try #require(ledger.bindings[binding])
        }
        func delivery(_ offset: Double) throws -> BotEvent {
            let payload = GroupS07aInteractionTests.payload(now: now.addingTimeInterval(offset))
            return try #require(DiscordInteraction(payload, bot: "47", now: now)).event
        }
        _ = try bind(scope, offset: -40)
        let first = try delivery(-35)
        let receipt = try ledger.accept(first, key: scope.key, now: now.addingTimeInterval(-30))
        #expect(receipt.status == "received")
        let target = try bind(other, offset: -20)
        #expect(ledger.messages.isEmpty)
        #expect(!ledger.canAcknowledge(first, receipt: receipt, key: scope.key, now: now))
        #expect(try ledger.accept(first, key: other.key, now: now).status == "duplicate")
        #expect(try ledger.accept(delivery(-25), key: other.key, now: now).status == "rejected")
        #expect(try ledger.accept(delivery(-12), key: other.key, now: now).status == "received")
        #expect(ledger.messages.count == 1)
        let subscription = try ledger.outbox.subscribe(target, approval: UUID(), event: .taskCompleted,
            fields: "status", template: "status.en", duration: "1h", now: now)
        func intent(_ event: String) throws -> BotOutbox.Intent {
            try ledger.outbox.intent(target, approval: UUID(), subscription: subscription.id,
                event: "task.completed", eventID: event, body: "Task completed.", message: nil, now: now)
        }
        let firstPlan = try intent("complete-1"), muted = try intent("complete-2"), withdrawn = try intent("complete-3")
        try ledger.outbox.enqueue(firstPlan, now: now)
        #expect(throws: (any Error).self) { try ledger.outbox.enqueue(firstPlan, now: now) }
        try ledger.outbox.enqueue(muted, now: now)
        try ledger.outbox.enqueue(withdrawn, now: now)
        let saved = OSAllocatedUnfairLock(initialState: ledger)
        try await DiscordFixture.run { fixture in
            try fixture.mode("ok")
            let result = try await fixture.api.send(firstPlan.body, to: peer) {
                try saved.withLock { try $0.outbox.claim(firstPlan, now: .now) }
            }
            let row = try saved.withLock { try $0.outbox.finish(firstPlan, result: result, now: .now) }
            #expect(row.status == .sent && row.messageID == "96")
            let unsubscribe = GroupS07aInteractionTests.payload("unsubscribe", options: [])
            let item = try #require(DiscordInteraction(unsubscribe, bot: "47", now: .now))
            await #expect(throws: (any Error).self) {
                try await fixture.api.send(withdrawn.body, to: peer) {
                    try saved.withLock { ledger in
                        _ = try ledger.accept(item.event, key: other.key, now: .now)
                        try ledger.outbox.claim(withdrawn, now: .now)
                    }
                }
            }
            let silent = OSAllocatedUnfairLock(initialState: ledger)
            await #expect(throws: (any Error).self) {
                try await fixture.api.send(muted.body, to: peer) {
                    try silent.withLock { ledger in
                        ledger.bindings[target.id]?.muted = true
                        ledger.retireDetached(now: .now)
                        try ledger.outbox.claim(muted, now: .now)
                    }
                }
            }
            #expect(try fixture.trace() == ["message"])
        }
        #expect(saved.withLock { $0.outbox.subscriptions.isEmpty })
        ledger.prune(now: .now, allowed: [])
        #expect(ledger.bindings.isEmpty && ledger.messages.isEmpty)
    }
}
#endif
