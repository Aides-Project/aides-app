import Foundation
import Testing
@testable import AidesServer

extension GroupH04CoreTests {
    @Test(arguments: ["telegram", "discord"])
    func delayedMessageRetainsOriginalExpiry(_ platform: String) throws {
        var ledger = BotLedger()
        let target = scope(platform)
        _ = try bind(&ledger, to: target, at: now)
        let sent = now.addingTimeInterval(1)
        let received = sent.addingTimeInterval(BotLedger.retention - 10)
        let event = BotEvent(id: "7", peer: peer, sentAt: sent, command: .deliver("delayed"))
        _ = try ledger.accept(event, key: target.key, now: received)
        let inbox = try ledger.view("inbox", scope: target, input: .object([:]), now: received)
        let row = try #require(inbox["messages"]?.arrayValue?.first)
        #expect(row["expires"]?.intValue == Int(received.timeIntervalSince1970) + 10)
    }
}
