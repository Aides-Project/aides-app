import Foundation
import Testing
@testable import AidesServer

struct GroupH04CoreTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let peer = BotPeer(sender: "71", chat: "71", guild: nil)
    func scope(_ platform: String = "telegram") -> BotScope {
        BotScope(workspace: UUID(), area: UUID(), installation: UUID(), connection: UUID(),
                 generation: UUID(), platform: platform, bot: "10")
    }
    func bind(_ ledger: inout BotLedger, to target: BotScope, at time: Date, event: String = "1") throws -> UUID {
        let (code, _) = try ledger.issue(target, now: time)
        let incoming = BotEvent(id: event, peer: peer, sentAt: time, command: .bind(code: code, notify: true))
        let pending = try ledger.accept(incoming, key: target.key, now: time)
        #expect(pending.status == "pending")
        #expect(ledger.canAcknowledge(incoming, receipt: pending, key: target.key, now: time))
        let proposal = try #require(ledger.proposals.values.first)
        #expect(throws: (any Error).self) {
            try ledger.confirm(proposal.id, scope: target, peer: peer, consent: false, now: time)
        }
        let id = try ledger.confirm(proposal.id, scope: target, peer: peer, consent: true, now: time)
        #expect(!ledger.canAcknowledge(incoming, receipt: pending, key: target.key, now: time))
        #expect(throws: (any Error).self) {
            try ledger.confirm(proposal.id, scope: target, peer: peer, consent: true, now: time)
        }
        return id
    }

    @Test(arguments: ["telegram", "discord"])
    func cutoverRejectsOldEventsAndResponses(_ platform: String) throws {
        var ledger = BotLedger()
        let a = scope(platform)
        let b = BotScope(workspace: a.workspace, area: UUID(), installation: a.installation, connection: a.connection,
                         generation: a.generation, platform: platform, bot: a.bot)
        let first = try bind(&ledger, to: a, at: now)
        let later = now.addingTimeInterval(2)
        let initial = BotEvent(id: "5", peer: peer, sentAt: later, command: .deliver("/approve everything"))
        let receipt = try ledger.accept(initial, key: a.key, now: later)
        #expect(ledger.messages.count == 1)
        #expect(ledger.canAcknowledge(initial, receipt: receipt, key: a.key, now: later))
        let cut = now.addingTimeInterval(5)
        let second = try bind(&ledger, to: b, at: cut, event: "6")
        #expect(first != second)
        #expect(ledger.bindings.count == 1)
        #expect(ledger.messages.isEmpty)
        ledger = try JSONDecoder().decode(BotLedger.self, from: JSONEncoder().encode(ledger))
        #expect(!ledger.canAcknowledge(initial, receipt: receipt, key: b.key, now: cut))
        let fresh = cut.addingTimeInterval(1)
        let replay = try ledger.accept(initial, key: b.key, now: fresh)
        #expect(replay.status == "duplicate")
        for (id, date) in [("8", later), ("9", cut), ("10", fresh.addingTimeInterval(1))] {
            let backlog = BotEvent(id: id, peer: peer, sentAt: date, command: .deliver("old"))
            #expect(try ledger.accept(backlog, key: b.key, now: fresh).status == "rejected")
        }
        #expect(ledger.messages.isEmpty)
        let item = BotEvent(id: "7", peer: peer, sentAt: fresh, command: .deliver("new"))
        let accepted = try ledger.accept(item, key: b.key, now: fresh)
        #expect(accepted.status == "received")
        #expect(ledger.messages.values.first?.binding == second)
        for _ in 0..<1000 {
            let duplicate = try ledger.accept(item, key: b.key, now: fresh)
            #expect(duplicate.status == "duplicate")
            #expect(duplicate.id == nil)
        }
        #expect(ledger.messages.count == 1)
        ledger.prune(now: fresh, allowed: [a])
        #expect(ledger.messages.isEmpty && ledger.bindings.isEmpty && !ledger.seen.isEmpty)
        ledger.prune(now: fresh.addingTimeInterval(BotLedger.retention), allowed: [])
        #expect(ledger.seen.isEmpty)
        #expect(try ledger.accept(item, key: a.key, now: fresh.addingTimeInterval(BotLedger.retention)).status == "rejected")
    }

    @Test func noAmbientAuthorityOrSharedReceipt() throws {
        var ledger = BotLedger()
        let target = scope()
        let id = try bind(&ledger, to: target, at: now)
        let later = now.addingTimeInterval(1)
        let message = BotEvent(id: "2", peer: peer, sentAt: later, command: .deliver("only data"))
        let receipt = try ledger.accept(message, key: target.key, now: later)
        let receiptID = try #require(receipt.id)
        for (index, other) in [BotPeer(sender: "71", chat: "88", guild: nil), .init(sender: "10", chat: "10", guild: nil),
                               .init(sender: "71", chat: "71", guild: "1"), .init(sender: "72", chat: "72", guild: nil)].enumerated() {
            let query = BotEvent(id: String(index + 3), peer: other, sentAt: later, command: .receipt(receiptID))
            #expect(try ledger.accept(query, key: target.key, now: later).status == "rejected")
        }
        let own = BotEvent(id: "11", peer: peer, sentAt: later, command: .receipt(receiptID))
        #expect(try ledger.accept(own, key: target.key, now: later).id == receiptID)
        let unsubscribe = BotEvent(id: "12", peer: peer, sentAt: later, command: .unsubscribe)
        #expect(try ledger.accept(unsubscribe, key: target.key, now: later).status == "unsubscribed")
        #expect(ledger.bindings[id]?.consent == false)
        ledger.messages[receiptID] = nil
        #expect(!ledger.canAcknowledge(message, receipt: receipt, key: target.key, now: later))
        #expect(try ledger.accept(message, key: target.key, now: later).status == "duplicate")
        #expect(ledger.messages.isEmpty)
    }

    @Test func shortCodesAreSingleUseAndTimeBound() throws {
        var ledger = BotLedger()
        let target = scope()
        let (code, expiry) = try ledger.issue(target, now: now)
        #expect(code.count == 10)
        let late = BotEvent(id: "1", peer: peer, sentAt: expiry, command: .bind(code: code, notify: true))
        #expect(try ledger.accept(late, key: target.key, now: expiry).status == "rejected")
        let (next, _) = try ledger.issue(target, now: expiry)
        let command = BotCommand.bind(code: next, notify: false)
        let incoming = BotEvent(id: "2", peer: peer, sentAt: expiry, command: command)
        #expect(try ledger.accept(incoming, key: target.key, now: expiry).status == "pending")
        let replay = BotEvent(id: "3", peer: peer, sentAt: expiry, command: command)
        #expect(try ledger.accept(replay, key: target.key, now: expiry).status == "rejected")
        #expect(ledger.bindings.isEmpty)
        let message = BotEvent(id: "4", peer: peer, sentAt: expiry, command: .deliver("still unbound"))
        #expect(try ledger.accept(message, key: target.key, now: expiry).status == "rejected")
    }
}

extension GroupH04CoreTests {
    @Test func unrelatedTrafficCannotConsumeReplayBudgetOrPreventUnsubscribe() throws {
        let target = scope()
        var ledger = BotLedger()
        let binding = try bind(&ledger, to: target, at: now)
        let later = now.addingTimeInterval(1)
        let other = BotPeer(sender: "44", chat: "44", guild: nil)
        for id in 100..<1100 {
            let unknown = BotEvent(id: String(id), peer: other, sentAt: later, command: .deliver("unsolicited"))
            #expect(try ledger.accept(unknown, key: target.key, now: later).status == "rejected")
        }
        #expect(ledger.seen.count == 1)
        for _ in 0..<512 {
            let id = UUID()
            ledger.messages[id] = .init(id: id, binding: binding, event: "1", received: later,
                                        expires: later.addingTimeInterval(300), text: "private")
        }
        let event = BotEvent(id: "3", peer: peer, sentAt: later, command: .deliver("over limit"))
        #expect(try ledger.accept(event, key: target.key, now: later).status == "rejected")
        let withdrawal = BotEvent(id: "4", peer: peer, sentAt: later, command: .unsubscribe)
        #expect(try ledger.accept(withdrawal, key: target.key, now: later).status == "unsubscribed")
        #expect(ledger.bindings[binding]?.consent == false)
    }
}
