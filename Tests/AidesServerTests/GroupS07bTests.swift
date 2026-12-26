import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupS07bTests {
    private let now = 1_800_000_000
    private let id = 3_000_000_000_321

    private func update(_ index: Int, _ text: String = "/deliver 用户原文", _ fields: [String: CJ] = [:]) -> CJ {
        let message: [String: CJ] = [
            "message_id":.number(9), "date":.number(Double(now)), "text":.string(text),
            "chat":.object(["id":.number(Double(id)), "type":.string("private")]),
            "from":.object(["is_bot":.bool(false), "id":.number(Double(id))])
        ]
        return .object(["update_id":.number(Double(index)), "message":.object(message.merging(fields) { _, new in new })])
    }

    @Test func personalCommandsAndDurableOffset() throws {
        let receipt = UUID()
        let batch = try TelegramBatch(.array([
            update(9,"/unsubscribe"), update(6,"/bind ABCDE23456 notify"), update(7), update(7),
            update(8,"/receipt " + receipt.uuidString), update(20,"/approve all")
        ]), now: now)
        #expect(batch.maximum == 20)
        #expect(batch.events.map(\.id) == ["6","7","8","9"])
        guard batch.events.count == 4, case .bind("ABCDE23456",true) = batch.events[0].command,
              case .deliver("用户原文") = batch.events[1].command,
              case .receipt(let requested) = batch.events[2].command,
              case .unsubscribe = batch.events[3].command else { Issue.record("Wrong command"); return }
        #expect(requested == receipt)
        #expect(batch.events.allSatisfy { $0.peer.chat == String(id) && $0.peer.sender == $0.peer.chat && $0.peer.guild == nil })
        let cursor = TelegramCursor(.init(value: nil, gap: false), now: now)
        #expect(cursor.offset == nil)
        let saved = try #require(cursor.checkpoint(maximum: batch.maximum, now: now))
        let restored = TelegramCursor(saved, now: now + 1)
        #expect(restored.offset == 21)
        let idle = try #require(restored.checkpoint(maximum: nil, now: now + 2))
        #expect(TelegramCursor(idle, now: now + 3).offset == nil)
        #expect(TelegramCursor(saved, now: now + 86400).gap)
        #expect(TelegramCursor(saved, now: now + 7 * 86400).offset == nil)
        #expect(TelegramCursor(saved, now: now - 1).offset == nil)
        #expect(try TelegramBatch(.array([update(0)]), now: now).maximum == 0)
    }

    @Test func untrustedMessageFormsNeverProduceEvents() throws {
        let denied: [[String: CJ]] = [
            ["from":.object(["is_bot":.bool(true),"id":.number(Double(id))])],
            ["from":.object(["is_bot":.bool(false),"id":.number(Double(id+1))])],
            ["chat":.object(["type":.string("group"),"id":.number(Double(id))])],
            ["date":.number(Double(now-86400))], ["date":.number(Double(now+31))],
            ["forward_origin":.object([:])], ["is_automatic_forward":.bool(true)],
            ["sender_chat":.object([:])], ["via_bot":.object([:])], ["forward_from":.object([:])],
            ["guest_query_id":.string("another-chat")], ["business_connection_id":.string("another-chat")],
            ["edit_date":.number(Double(now))], ["message_thread_id":.number(2)]
        ]
        var rows = denied.enumerated().map { update($0.offset, "/unsubscribe", $0.element) }
        rows.append(.object(["update_id":.number(99),"edited_message":.object([:])]))
        let batch = try TelegramBatch(.array(rows),now:now)
        #expect(batch.events.isEmpty)
        #expect(batch.maximum == 99)
        let texts = ["/bind ABCDE23456 notify all","/deliver ","/start","/receipt bad","/admin",
                     "/deliver " + String(repeating:"x", count:4097),"/unsubscribe now","/bind ABCDE12345","plain text"]
        #expect(try TelegramBatch(.array(texts.enumerated().map { update($0.offset,$0.element) }),now:now).events.isEmpty)
    }

    @Test func malformedBatchAndAmbiguousDuplicatesDoNotAdvance() {
        for rows in [[update(1),.object([:])], [update(1),update(1,"/unsubscribe")], [update(-1)],
                     [update(Int.max)], Array(repeating:update(1), count:TelegramBatch.limit + 1)] {
            #expect(throws: ComponentAdapterError.invalid) { try TelegramBatch(.array(rows),now:now) }
        }
    }

    @Test func onlySuccessfulMatchingReceiptsMayBeAcknowledged() throws {
        var ledger = BotLedger()
        let scope = BotScope(workspace:UUID(),area:UUID(),installation:UUID(),connection:UUID(),
                             generation:UUID(),platform:"telegram",bot:"47")
        let time = Date(timeIntervalSince1970:Double(now))
        let event = try #require(TelegramBatch(.array([update(1)]),now:now).events.first)
        let peer = event.peer
        let binding = BotBinding(id:UUID(),scope:scope,peer:peer,since:time.addingTimeInterval(-3),muted:false,consent:true)
        ledger.bindings[binding.id] = binding
        let ok = try ledger.accept(event,key:scope.key,now:time)
        let matched = try #require(ok.id)
        #expect(TelegramBatch.acknowledgement(event,ok) == "received " + matched.uuidString)
        #expect(ledger.canAcknowledge(event,receipt:ok,key:scope.key,now:time))
        let duplicate = try ledger.accept(event,key:scope.key,now:time)
        #expect(TelegramBatch.acknowledgement(event,duplicate) == nil)
        let query = try #require(TelegramBatch(.array([update(2,"/receipt " + matched.uuidString)]),now:now).events.first)
        let receipt = try ledger.accept(query,key:scope.key,now:time)
        #expect(TelegramBatch.acknowledgement(query,receipt) == "received " + matched.uuidString)
        #expect(TelegramBatch.acknowledgement(event,receipt) == nil)
        ledger.bindings[binding.id] = nil
        #expect(!ledger.canAcknowledge(query,receipt:receipt,key:scope.key,now:time))
        let other = try #require(TelegramBatch(.array([update(3)]),now:now).events.first)
        let denied = try ledger.accept(other,key:scope.key,now:time)
        #expect(TelegramBatch.acknowledgement(other,denied) == nil)
    }
}
