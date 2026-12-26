import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupH04CorePageTests {
    @Test(arguments: ["discord", "telegram"])
    func retireOnlyTheAffectedConnectorAndPage(_ profile: String) throws {
        let connector = UUID(), other = UUID(), now = Date.now
        var scope = GroupH04CoreTests().scope(profile)
        scope.connector = connector
        let id = UUID(), peer = BotPeer(sender: "71", chat: "71", guild: profile == "discord" ? "72" : nil)
        let target = BotBinding(id: id, scope: scope, peer: peer, since: now, muted: false, consent: true)
        var ledger = BotLedger(), access = BotPageAccess()
        ledger.bindings[id] = target
        let rule = try ledger.outbox.subscribe(target, approval: UUID(), event: .projectCompleted, fields: "status",
                                                template: "status.en", duration: "1h", now: now)
        let inbox = try #require(BotPagePin(entry: profile, connector: connector, operation: "inbox", access: access))
        let outbox = try #require(BotPagePin(entry: profile, connector: connector, operation: "outbox", access: access))
        let notify = try #require(BotPagePin(entry: profile, connector: connector, operation: "notify", access: access))
        let unrelated = try #require(BotPagePin(entry: profile, connector: other, operation: "outbox", access: access))
        var next = ledger
        try next.outbox.unsubscribe(rule.id, target: target)
        access.retire(from: ledger, to: next)
        #expect(inbox.valid(in: access))
        #expect(!outbox.valid(in: access))
        #expect(!notify.valid(in: access))
        #expect(unrelated.valid(in: access))
        let latest = try #require(BotPagePin(entry: profile, connector: connector, operation: "outbox", access: access))
        var changed = next
        changed.bindings[id] = nil
        access.retire(from: next, to: changed)
        #expect(!latest.valid(in: access))
        #expect(!inbox.valid(in: access))
        #expect(unrelated.valid(in: access))
        access.retire(from: changed, to: ledger)
        #expect(!inbox.valid(in: access))
        #expect(!outbox.valid(in: access))
    }
}
