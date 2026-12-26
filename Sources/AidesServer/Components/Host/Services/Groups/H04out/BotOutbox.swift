import CryptoKit
import Foundation

enum BotDeliveryResult: Sendable {
    case accepted(messageID: String)
    case refused
    case rateLimited(seconds: Int)
    case unknown
}

/// Only the status vocabulary is templated. Never interpolate the business
/// object, its title, inbox text or model output into a notification.
enum BotNotice: String, Codable, Sendable {
    case projectCompleted = "project.completed"
    case taskCompleted = "task.completed"
    case taskFailed = "task.failed"

    func text(template: String) throws -> String {
        switch (self, template) {
        case (.projectCompleted, "status.en"): "Project completed."
        case (.projectCompleted, "status.zh"): "项目已完成。"
        case (.taskCompleted, "status.en"): "Task completed."
        case (.taskCompleted, "status.zh"): "任务已完成。"
        case (.taskFailed, "status.en"): "Task failed."
        case (.taskFailed, "status.zh"): "任务失败。"
        default: throw ComponentAdapterError.invalid
        }
    }
}

/// Stored inside the encrypted workspace BotLedger. Each binding is an
/// immutable destination generation, not a mutable alias for a conversation.
struct BotOutbox: Codable, Sendable {
    struct Subscription: Codable, Sendable {
        let id: UUID
        let binding: UUID
        let event: BotNotice
        let template: String
        let expires: Date
    }

    enum Status: String, Codable, Sendable {
        case queued, sent, failed, unknown, rateLimited, cancelled
    }

    struct Delivery: Codable, Sendable {
        let approval: UUID
        let binding: UUID
        let subscription: UUID?
        let event: String
        let eventID: String
        var status: Status
        var updated: Date
        var retryAt: Date?
        var messageID: String?
    }

    /// The plaintext lives only in the approved invocation, never the journal.
    struct Intent: Sendable {
        let key: String
        let approval: UUID
        let binding: UUID
        let subscription: UUID?
        let event: String
        let eventID: String
        let body: String
    }

    private(set) var subscriptions: [UUID:Subscription] = [:]
    private(set) var deliveries: [String:Delivery] = [:]
    // Retain only a bounded, non-reversible dedup marker on withdrawal.
    private var retired: [String:Date] = [:]

    static func eligible(_ target: BotBinding) -> Bool {
        guard target.consent, !target.muted, target.peer.valid(for:target.scope.key) else { return false }
        switch target.scope.platform {
        case "discord": return target.peer.guild != nil
        case "telegram": return target.peer.guild == nil && target.peer.chat == target.peer.sender
        default: return false
        }
    }

    mutating func prune(bindings: [UUID:BotBinding], now: Date) {
        func live(_ id: UUID) -> Bool {
            guard let target = bindings[id], target.id == id else { return false }
            return Self.eligible(target)
        }
        subscriptions = subscriptions.filter { live($0.value.binding) && $0.value.expires > now }
        retired = retired.filter { $0.value > now }
        for (key, row) in deliveries {
            let end = row.updated.addingTimeInterval(86_400)
            if end <= now {
                deliveries[key] = nil
            } else if !live(row.binding) {
                retired[key] = end
                deliveries[key] = nil
            } else if row.status == .queued &&
                        (now.timeIntervalSince(row.updated) >= 300 ||
                         row.subscription.map({ subscriptions[$0] == nil }) == true) {
                deliveries[key]?.status = .cancelled
            }
        }
    }

    mutating func subscribe(_ target: BotBinding, approval: UUID, event: BotNotice,
                            fields: String, template: String, duration: String, now: Date) throws -> Subscription {
        guard Self.eligible(target), fields == "status",
              let seconds = ["1h":3600, "1d":86400, "7d":604800][duration] else {
            throw ComponentAdapterError.denied
        }
        _ = try event.text(template:template)
        guard subscriptions[approval] == nil,
              !subscriptions.values.contains(where:{ $0.binding == target.id && $0.event == event }) else {
            throw ComponentAdapterError.conflict
        }
        guard subscriptions.count < 256 else { throw ComponentAdapterError.limit }
        let record = Subscription(id:approval, binding:target.id, event:event, template:template,
                                  expires:now.addingTimeInterval(Double(seconds)))
        subscriptions[approval] = record
        return record
    }

    mutating func unsubscribe(_ id: UUID, target: BotBinding) throws {
        guard subscriptions[id]?.binding == target.id else { throw ComponentAdapterError.denied }
        subscriptions[id] = nil
        for (key, row) in deliveries where row.subscription == id && row.status == .queued {
            deliveries[key]?.status = .cancelled
        }
    }

    func intent(_ target: BotBinding, approval: UUID, subscription: UUID?, event: String,
                eventID: String, body: String, message: BotMessage?, now: Date) throws -> Intent {
        guard Self.eligible(target) else { throw ComponentAdapterError.denied }
        if let subscription {
            guard let rule = subscriptions[subscription], rule.expires > now,
                  rule.binding == target.id, rule.event.rawValue == event, message == nil,
                  eventID.wholeMatch(of: /[A-Za-z0-9_-]{1,96}/) != nil,
                  try rule.event.text(template:rule.template).utf8.elementsEqual(body.utf8)
            else { throw ComponentAdapterError.denied }
        } else {
            guard event == "reply", let message, message.id.uuidString == eventID,
                  message.binding == target.id, message.expires > now,
                  (1...1000).contains(body.utf8.count),
                  body.trimmingCharacters(in:.whitespacesAndNewlines) == body,
                  body.rangeOfCharacter(from:.controlCharacters) == nil,
                  !body.contains(where: { $0.isNewline || "@<>＠".contains($0) })
            else { throw ComponentAdapterError.denied }
        }
        // No area, binding, account generation, sender or approver in this key.
        // Two consenting members of the same channel share one destination.
        let destination = [target.scope.workspace.uuidString, target.scope.platform, target.scope.bot,
                           target.peer.guild ?? "", target.peer.chat, event, eventID]
        let key = Data(SHA256.hash(data:try JSONEncoder().encode(destination))).base64EncodedString()
        return Intent(key:key, approval:approval, binding:target.id, subscription:subscription,
                      event:event, eventID:eventID, body:body)
    }

    /// Reserve atomically under BotChannel.transact. A new approval may retry
    /// only after a definitive throttle and the full server backoff.
    mutating func enqueue(_ plan: Intent, now: Date) throws {
        guard retired[plan.key] == nil else { throw ComponentAdapterError.conflict }
        if let previous = deliveries[plan.key] {
            guard previous.status == .rateLimited, let retry = previous.retryAt, retry <= now,
                  previous.approval != plan.approval, previous.binding == plan.binding,
                  previous.subscription == plan.subscription else { throw ComponentAdapterError.conflict }
        } else if deliveries.count + retired.count >= 1024 {
            throw ComponentAdapterError.limit
        }
        deliveries[plan.key] = Delivery(approval:plan.approval, binding:plan.binding,
            subscription:plan.subscription, event:plan.event, eventID:plan.eventID, status:.queued, updated:now)
    }

    /// Write ahead. A crash from this point onward is indistinguishable from
    /// a lost acknowledgement and must never cause an automatic retry.
    mutating func claim(_ plan: Intent, now: Date) throws {
        guard let row = deliveries[plan.key], row.approval == plan.approval, row.binding == plan.binding,
              row.subscription == plan.subscription, row.status == .queued, now >= row.updated,
              now.timeIntervalSince(row.updated) < 300,
              plan.subscription.map({ (subscriptions[$0]?.expires ?? .distantPast) > now }) ?? true
        else { throw ComponentAdapterError.conflict }
        deliveries[plan.key]?.status = .unknown
        deliveries[plan.key]?.updated = now
    }

    mutating func finish(_ plan: Intent, result: BotDeliveryResult, now: Date) throws -> Delivery {
        guard var row = deliveries[plan.key], row.approval == plan.approval,
              row.status == .unknown || row.status == .queued else { throw ComponentAdapterError.conflict }
        if row.status == .queued {
            // An adapter cannot claim success without passing beforeWrite.
            row.status = .failed
        } else {
            switch result {
            case .accepted(let id) where BotKey.validID(id):
                row.status = .sent
                row.messageID = id
            case .refused: row.status = .failed
            case .rateLimited(let seconds) where (1...86_400).contains(seconds):
                row.status = .rateLimited
                row.retryAt = now.addingTimeInterval(Double(seconds))
            default: break
            }
        }
        row.updated = now
        deliveries[plan.key] = row
        return row
    }
}
