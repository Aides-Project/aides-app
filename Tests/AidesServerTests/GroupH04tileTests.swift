import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupH04tileTests {
    @Test(arguments: ["discord", "telegram"])
    func countsOnlyCurrentUnexpiredRowsAndEligibleUnknowns(_ platform: String) throws {
        let scope = BotScope(workspace: UUID(), area: UUID(), installation: UUID(), connection: UUID(),
                             generation: UUID(), platform: platform, bot: "10")
        let peer = BotPeer(sender: "71", chat: "71", guild: platform == "discord" ? "72" : nil)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var ledger = BotLedger()
        let since = now.addingTimeInterval(-5)
        let (code, _) = try ledger.issue(scope, now: since)
        let event = BotEvent(id: "1", peer: peer, sentAt: since, command: .bind(code: code, notify: true))
        _ = try ledger.accept(event, key: scope.key, now: since)
        #expect(ledger.widgetStatus(scope, sendGranted: true, now: now)["pending"] == .int(0))
        let proposal = try #require(ledger.proposals.values.first)
        let id = try ledger.confirm(proposal.id, scope: scope, peer: peer, consent: true, now: since)
        let binding = try #require(ledger.bindings[id])
        for number in 2...52 {
            let item = BotEvent(id: String(number), peer: peer, sentAt: now, command: .deliver("private message"))
            _ = try ledger.accept(item, key: scope.key, now: now)
        }
        let message = try #require(ledger.messages.values.first)
        let intent = try ledger.outbox.intent(binding, approval: UUID(), subscription: nil, event: "reply",
            eventID: message.id.uuidString, body: "private reply", message: message, now: now)
        try ledger.outbox.enqueue(intent, now: now)
        #expect(ledger.widgetStatus(scope, sendGranted: true, now: now)["unknown"] == .int(0))
        try ledger.outbox.claim(intent, now: now)
        let before = ledger.widgetStatus(scope, sendGranted: true, now: now)
        #expect(before == .object(["pending": .int(51), "unknown": .int(1), "updated": .int(0),
                                  "status": .string("connecting"), "gap": .bool(false)]))
        #expect(ledger.widgetStatus(scope, sendGranted: false, now: now)["unknown"] == .int(0))
        let later = now.addingTimeInterval(BotLedger.retention)
        let expired = ledger.widgetStatus(scope, sendGranted: true, now: later)
        #expect(expired["pending"] == .int(0) && expired["unknown"] == .int(0))
        _ = try ledger.view("dismiss", scope: scope, input: .object(["message": .id(message.id)]), now: now)
        #expect(ledger.widgetStatus(scope, sendGranted: true, now: now)["pending"] == .int(50))
        ledger.bindings[id]?.muted = true
        #expect(ledger.widgetStatus(scope, sendGranted: true, now: now)["unknown"] == .int(0))
        ledger.bindings[id]?.muted = false
        let revoke = BotEvent(id: "53", peer: peer, sentAt: now, command: .unsubscribe)
        _ = try ledger.accept(revoke, key: scope.key, now: now)
        #expect(ledger.widgetStatus(scope, sendGranted: true, now: now)["unknown"] == .int(0))
        _ = try ledger.view("unbind", scope: scope, input: .object(["binding": .id(id)]), now: now)
        #expect(ledger.widgetStatus(scope, sendGranted: true, now: now)["pending"] == .int(0))
    }

    @Test(arguments: ["discord", "telegram"])
    func onlyTheLiveReceiverIsReadyAndStreamsNeverCrossAreas(_ platform: String) async throws {
        let scope = BotScope(workspace: UUID(), area: UUID(), installation: UUID(), connection: UUID(),
                             generation: UUID(), platform: platform, bot: "10")
        let other = BotScope(workspace: scope.workspace, area: UUID(), installation: scope.installation,
                             connection: scope.connection, generation: scope.generation, platform: platform, bot: scope.bot)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let blank = CJ.object(["pending": .int(0), "unknown": .int(0), "updated": .int(0),
                               "status": .string("offline"), "gap": .bool(false)])
        try await BotConsumers.run(scope.key) { lease in
            var ledger = BotLedger()
            let peer = BotPeer(sender: "11", chat: "11", guild: nil)
            let id = UUID()
            ledger.bindings[id] = .init(id: id, scope: scope, peer: peer, since: now, muted: false, consent: false)
            let stream = BotStream(key: scope.key, connection: scope.connection, generation: scope.generation,
                                   status: "ready", lease: lease, updated: now)
            let incoming = BotEvent(id: "1", peer: peer, sentAt: now.addingTimeInterval(1), command: .deliver("secret"))
            let checkpoint = BotCheckpoint(value: "sensitive cursor", gap: false)
            _ = try ledger.commit([incoming], stream: stream, checkpoint: checkpoint, now: incoming.sentAt)
            #expect(ledger.widgetStatus(other, sendGranted: true, now: incoming.sentAt) == blank)
            let ready = ledger.widgetStatus(scope, sendGranted: false, now: incoming.sentAt)
            #expect(ready == .object(["pending": .int(1), "unknown": .int(0), "updated": .int(1_800_000_001),
                                     "status": .string("ready"), "gap": .bool(false)]))
            var replay = try JSONDecoder().decode(BotLedger.self, from: JSONEncoder().encode(ledger))
            replay.streams[scope.key]?.lease = UUID()
            let offline = replay.widgetStatus(scope, sendGranted: true, now: incoming.sentAt)
            #expect(offline["status"] == .string("offline"))
            let later = incoming.sentAt.addingTimeInterval(BotLedger.retention)
            #expect(replay.widgetStatus(scope, sendGranted: true, now: later)["gap"] == .bool(true))
            let missed = BotCheckpoint(value: nil, gap: true)
            _ = try replay.commit([incoming], stream: stream, checkpoint: missed, now: incoming.sentAt)
            let resumed = replay.widgetStatus(scope, sendGranted: true, now: incoming.sentAt)
            #expect(resumed["status"] == .string("ready") && resumed["pending"] == .int(1) && resumed["gap"] == .bool(true))
            for status in ["conflict", "paused", "connecting", "offline", "sensitive cursor"] {
                replay.streams[scope.key]?.status = status
                let result = replay.widgetStatus(scope, sendGranted: false, now: incoming.sentAt)
                #expect(result["status"] == .string(status == "sensitive cursor" ? "offline" : status))
            }
        }
    }
}
