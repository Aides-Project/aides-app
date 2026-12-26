import AidesCore
import Foundation

/// The next offset acknowledges an entire durable batch. Never send it just
/// because a response parsed. After a week of inactivity Telegram may choose a
/// smaller random ID. An empty queue no longer needs an acknowledgement.
struct TelegramCursor: Sendable {
    private static let retention = 24 * 60 * 60
    private let lastPoll: Int
    let offset: Int?
    let gap: Bool

    init(_ saved: BotCheckpoint, now: Int) {
        guard let value = saved.value else {
            offset = nil
            lastPoll = 0
            gap = saved.gap
            return
        }
        let fields = value.split(separator: "|")
        guard fields.count == 2, let next = Int(fields[0]), (0...2_147_483_648).contains(next),
              let poll = Int(fields[1]), poll > 0, poll <= now, now - poll < Self.retention else {
            offset = nil
            lastPoll = 0
            gap = true
            return
        }
        offset = next == 0 ? nil : next
        lastPoll = poll
        gap = saved.gap
    }

    func checkpoint(maximum: Int?, now: Int) -> BotCheckpoint? {
        // Do not rewrite the encrypted ledger for every idle long poll.
        if maximum == nil, offset == nil, lastPoll > 0, now >= lastPoll, now - lastPoll < 900 { return nil }
        let next = maximum.map { $0 + 1 } ?? 0
        return BotCheckpoint(value: "\(next)|\(now)", gap: gap)
    }
}

struct TelegramBatch: Sendable {
    static let limit = 20
    let events: [BotEvent]
    let maximum: Int?

    init(_ result: CJ, now: Int) throws {
        guard let rows = result.arrayValue, rows.count <= Self.limit else { throw ComponentAdapterError.invalid }
        var updates = [Int: CJ]()
        for row in rows {
            guard let id = row["update_id"]?.intValue, (0...2_147_483_647).contains(id),
                  updates[id] == nil || updates[id] == row else { throw ComponentAdapterError.invalid }
            updates[id] = row
        }
        // A malformed envelope cannot advance anything. A valid update of
        // another type (including one queued before allowed_updates) can.
        maximum = updates.keys.max()
        events = updates.keys.sorted().compactMap { id in
            guard let row = updates[id], row.objectValue?.count == 2, let message = row["message"],
                  let keys = message.objectValue?.keys,
                  Set(keys).isSubset(of: ["message_id","from","date","chat","text","entities"]),
                  let messageID = message["message_id"]?.intValue, messageID > 0,
                  let sent = message["date"]?.intValue, sent > now - 86400, sent <= now + 30,
                  message["chat"]?["type"] == .string("private"),
                  message["from"]?["is_bot"] == .bool(false),
                  let sender = message["from"]?["id"]?.intValue, Self.validID(sender),
                  sender == message["chat"]?["id"]?.intValue,
                  let text = message["text"]?.stringValue, let command = Self.command(text) else { return nil }
            let peer = BotPeer(sender: String(sender), chat: String(sender), guild: nil)
            return BotEvent(id: String(id), peer: peer, sentAt: Date(timeIntervalSince1970: Double(sent)), command: command)
        }
    }

    static func validID(_ value: Int) -> Bool { value > 0 && value < (1 << 52) }

    private static func command(_ text: String) -> BotCommand? {
        if text == "/unsubscribe" { return .unsubscribe }
        if let match = text.wholeMatch(of: /\/bind ([A-HJ-NP-Z2-9]{10})( notify)?/) {
            return .bind(code: String(match.1), notify: match.2 != nil)
        }
        if text.hasPrefix("/receipt "), let id = UUID(uuidString: String(text.dropFirst(9))),
           text.utf8.count == 45 { return .receipt(id) }
        guard text.hasPrefix("/deliver ") else { return nil }
        let body = String(text.dropFirst(9))
        guard (1...4096).contains(body.utf8.count),
              !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !body.utf8.contains(0) else { return nil }
        return .deliver(body)
    }

    static func acknowledgement(_ event: BotEvent, _ receipt: BotReceipt) -> String? {
        guard event.id == receipt.event, receipt.status == "received", let id = receipt.id else { return nil }
        switch event.command {
        case .deliver: return "received " + id.uuidString
        case .receipt(let requested) where requested == id: return "received " + id.uuidString
        default: return nil
        }
    }
}
