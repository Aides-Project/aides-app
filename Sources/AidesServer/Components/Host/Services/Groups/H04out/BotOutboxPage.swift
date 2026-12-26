import AidesCore
import Foundation

/// All target identifiers and the exact outbound text appear in the private
/// workspace approval preview. They are assertions, never destination authority.
struct BotOutboxPage: Sendable {
    let operation: String
    let input: CJ
    let approval: UUID

    static func reviewer(_ receipt: CJ?, operation: String, origin: UUID, area: UUID, binding: UUID,
                         generation: UUID?, version: Int, now: Date) throws -> UUID {
        guard let row = receipt, row["source"] == .string("view"), row["serviceView"] == .bool(true),
              row["chatGesture"] == nil, row["pageGrant"] != nil, row["status"] == .string("dispatching"),
              row["operation"] == .string(operation), row["device"]?.uuid == origin,
              row["binding"]?.uuid == binding, let generation, row["generation"]?.uuid == generation,
              row["version"]?.intValue == version, row["area"]?.uuid == area,
              let approver = row["approver"]?.uuid, let decision = row["decisionTime"]?.intValue,
              (0..<300).contains(now.timeIntervalSince1970 - Double(decision) / 1000)
        else { throw ComponentAdapterError.denied }
        return approver
    }

    func target(in ledger: BotLedger, scope: BotScope) throws -> BotBinding {
        guard let id = input["binding"]?.uuid, let target = ledger.bindings[id], target.id == id,
              scope == target.scope, BotOutbox.eligible(target),
              input["resource"] == .string(scope.platform), input["bot"] == .string(scope.bot),
              input["sender"] == .string(target.peer.sender), input["chat"] == .string(target.peer.chat),
              (input["guild"] ?? .string("")) == .string(target.peer.guild ?? "")
        else { throw ComponentAdapterError.denied }
        return target
    }

    func update(_ ledger: inout BotLedger, scope: BotScope, now: Date) throws -> CJ {
        let target = try target(in:ledger, scope:scope)
        switch operation {
        case "subscribe":
            guard let event = input["event"]?.stringValue.flatMap(BotNotice.init(rawValue:))
            else { throw ComponentAdapterError.invalid }
            let rule = try ledger.outbox.subscribe(target, approval:approval, event:event,
                fields:input.field("fields"), template:input.field("template"), duration:input.field("duration"), now:now)
            return .object(["status":.string("subscribed"), "subscription":.id(rule.id),
                            "expiresAt":.int(Int(rule.expires.timeIntervalSince1970))])
        case "unsubscribe":
            try ledger.outbox.unsubscribe(input.identifier("subscription"),target:target)
            return .object(["status":.string("unsubscribed")])
        default: throw ComponentAdapterError.denied
        }
    }

    func prepare(_ ledger: BotLedger, scope: BotScope, now: Date) throws -> (BotPeer, BotOutbox.Intent) {
        let target = try target(in:ledger, scope:scope)
        guard let stream = ledger.streams[scope.key], stream.connection == scope.connection,
              stream.generation == scope.generation, stream.status == "ready"
        else { throw ComponentAdapterError.unavailable }
        let event: String
        let subscription: UUID?
        let message: BotMessage?
        switch operation {
        case "reply":
            event = "reply"
            subscription = nil
            message = ledger.messages[try input.identifier("eventID")]
        case "notify":
            event = try input.field("event")
            subscription = try input.identifier("subscription")
            message = nil
        default: throw ComponentAdapterError.denied
        }
        return try (target.peer, ledger.outbox.intent(target, approval:approval, subscription:subscription,
            event:event, eventID:input.field("eventID"), body:input.field("body"), message:message, now:now))
    }

    static func projection(_ ledger: BotLedger, scope: BotScope, now: Date) -> CJ {
        let targets = ledger.bindings.filter { $0.value.scope == scope && BotOutbox.eligible($0.value) }
        let subscriptions = ledger.outbox.subscriptions.values.sorted {
            $0.id.uuidString < $1.id.uuidString
        }.compactMap { rule -> CJ? in
            guard rule.expires > now, let target = targets[rule.binding] else { return nil }
            var fields: [String:CJ] = [
                "binding":.id(target.id), "bot":.string(scope.bot), "sender":.string(target.peer.sender),
                "chat":.string(target.peer.chat), "subscription":.id(rule.id), "event":.string(rule.event.rawValue),
                "fields":.string("status"), "template":.string(rule.template),
                "expiresAt":.int(Int(rule.expires.timeIntervalSince1970))
            ]
            fields["guild"] = target.peer.guild.map(CJ.string)
            return .object(fields)
        }
        let rows = ledger.outbox.deliveries.values.filter { targets[$0.binding] != nil }.sorted {
            if $0.updated == $1.updated { return $0.approval.uuidString < $1.approval.uuidString }
            return $0.updated > $1.updated
        }
        return .object(["status":.string("ok"), "subscriptions":.array(subscriptions),
                        "deliveries":.array(rows.prefix(100).map(\.projection)),
                        "unknown":.int(rows.filter { $0.status == .unknown }.count)])
    }
}

extension BotOutbox.Delivery {
    var projection: CJ {
        var fields: [String:CJ] = [
            "binding":.id(binding), "receipt":.id(approval), "event":.string(event),
            "eventID":.string(eventID), "status":.string(status.rawValue),
            "updatedAt":.int(Int(updated.timeIntervalSince1970))
        ]
        fields["messageID"] = messageID.map(CJ.string)
        fields["retryAt"] = retryAt.map { .int(Int($0.timeIntervalSince1970.rounded(.up))) }
        return .object(fields)
    }
}
