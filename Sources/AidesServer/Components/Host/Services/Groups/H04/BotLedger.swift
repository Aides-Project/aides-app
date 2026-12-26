import CryptoKit
import Foundation

/// Private host records. Neither a sender nor a receipt is ever a device, a
/// chat participant or an invocation. Bind only immutable provider identities.
struct BotPeer: Codable, Hashable, Sendable {
    let sender: String
    let chat: String
    let guild: String?

    func valid(for key: BotKey) -> Bool {
        guard BotKey.validID(sender), BotKey.validID(chat), sender != key.bot else { return false }
        switch key.platform {
        case "telegram": return guild == nil && sender == chat
        case "discord": return guild.map(BotKey.validID) ?? true
        default: return false
        }
    }
}

struct BotKey: Codable, Hashable, Sendable {
    let workspace: UUID
    let platform: String
    let bot: String

    static func validID(_ raw: String) -> Bool {
        guard raw.utf8.count <= 20, let id = UInt64(raw), id > 0 else { return false }
        return String(id) == raw
    }

    // Deliberately excludes area, connector, authorization and binding generation.
    func marker(_ event: String) -> Data {
        Data(SHA256.hash(data: Data([workspace.uuidString, platform, bot, event].joined(separator: "/").utf8)))
    }
}

struct BotScope: Codable, Hashable, Sendable {
    let workspace: UUID
    let area: UUID
    let installation: UUID
    let connection: UUID
    let generation: UUID
    let platform: String
    let bot: String
    var connector: UUID?
    var authority: String?
    var key: BotKey { .init(workspace: workspace, platform: platform, bot: bot) }
}

struct BotBinding: Codable, Sendable {
    let id: UUID
    let scope: BotScope
    let peer: BotPeer
    let since: Date
    var muted: Bool
    var consent: Bool
}

struct BotMessage: Codable, Sendable {
    let id: UUID
    let binding: UUID
    let event: String
    let received: Date
    let expires: Date
    let text: String
}

enum BotCommand: Sendable {
    case bind(code: String, notify: Bool)
    case deliver(String)
    case receipt(UUID)
    case unsubscribe
}

struct BotEvent: Sendable {
    let id: String
    let peer: BotPeer
    let sentAt: Date
    let command: BotCommand
}

struct BotReceipt: Sendable {
    let event: String
    let status: String
    let id: UUID?
    fileprivate var authority: UUID?
}

struct BotCheckpoint: Codable, Sendable {
    let value: String?
    let gap: Bool
}

struct BotStream: Codable, Sendable {
    let key: BotKey
    let connection: UUID
    let generation: UUID
    var checkpoint = BotCheckpoint(value: nil, gap: false)
    var status = "connecting"
    var lease: UUID?
    var updated: Date
    var stopped: Bool { status == "conflict" || status == "paused" }
}

struct BotChallenge: Codable, Sendable {
    let scope: BotScope
    let digest: Data
    let issued: Date
    let expires: Date
}

struct BotProposal: Codable, Sendable {
    let id: UUID
    let scope: BotScope
    let peer: BotPeer
    let consent: Bool
    let expires: Date
}

struct BotLedger: Codable, Sendable {
    private(set) var version = 1
    var bindings = [UUID: BotBinding]()
    var messages = [UUID: BotMessage]()
    var proposals = [UUID: BotProposal]()
    var challenges = [BotChallenge]()
    var streams = [BotKey: BotStream]()
    var seen = [Data: Date]()
    var outbox = BotOutbox()

    static let retention: TimeInterval = 24 * 60 * 60
    var scopes: Set<BotScope> {
        Set(bindings.values.map(\.scope) + challenges.map(\.scope) + proposals.values.map(\.scope))
    }

    mutating func issue(_ scope: BotScope, now: Date) throws -> (String, Date) {
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        var random = SystemRandomNumberGenerator()
        let code = String((0..<10).map { _ in alphabet[Int.random(in: alphabet.indices, using: &random)] })
        challenges.removeAll { $0.scope == scope }
        for (id, proposal) in proposals where proposal.scope == scope { proposals[id] = nil }
        guard challenges.count + proposals.count < 128,
              scopes.allSatisfy({ $0.key != scope.key || $0.connection == scope.connection }),
              streams[scope.key]?.stopped != true else { throw ComponentAdapterError.denied }
        let expires = now.addingTimeInterval(300)
        challenges.append(.init(scope: scope, digest: scope.key.marker(code), issued: now, expires: expires))
        return (code, expires)
    }

    /// The host calls this only from an approved paired View invocation.
    mutating func confirm(_ id: UUID, scope: BotScope, peer: BotPeer, consent: Bool, now: Date) throws -> UUID {
        guard let candidate = proposals[id], candidate.scope == scope, candidate.peer == peer,
              candidate.consent == consent, candidate.expires > now, peer.valid(for: scope.key),
              streams[scope.key]?.stopped != true else { throw ComponentAdapterError.denied }
        for (id, item) in proposals where item.scope.key == scope.key && item.peer == peer { proposals[id] = nil }
        for (id, item) in bindings where item.scope.key == scope.key && item.peer == peer { bindings[id] = nil }
        guard bindings.count < 256 else { throw ComponentAdapterError.limit }
        let newID = UUID()
        bindings[newID] = .init(id: newID, scope: scope, peer: peer, since: now, muted: false, consent: consent)
        retireDetached(now: now)
        return newID
    }

    mutating func retireDetached(now: Date) {
        for (id, message) in messages where message.expires <= now || bindings[message.binding] == nil {
            messages[id] = nil
        }
        outbox.prune(bindings: bindings, now: now)
    }

    /// Trimming never drops a live replay marker to make room for a new one.
    mutating func prune(now: Date, allowed: Set<BotScope>) {
        challenges.removeAll { $0.expires <= now || !allowed.contains($0.scope) }
        for (id, item) in proposals where item.expires <= now || !allowed.contains(item.scope) { proposals[id] = nil }
        for (id, item) in bindings where !allowed.contains(item.scope) { bindings[id] = nil }
        for (key, deadline) in seen where deadline <= now { seen[key] = nil }
        retireDetached(now: now)
    }

    mutating func accept(_ event: BotEvent, key: BotKey, now: Date) throws -> BotReceipt {
        let denied = BotReceipt(event: event.id, status: "rejected", id: nil)
        guard BotKey.validID(event.id) || (key.platform == "telegram" && event.id == "0"),
              event.peer.valid(for: key), event.sentAt <= now,
              now.timeIntervalSince(event.sentAt) < Self.retention else { return denied }
        let marker = key.marker(event.id)
        if let expires = seen[marker], expires > now {
            return BotReceipt(event: event.id, status: "duplicate", id: nil)
        }
        // Do not let traffic from strangers occupy the replay budget. Reserve
        // a marker only for an accepted effect. Even under load, withdrawing
        // consent is idempotent and must not wait for inbox capacity.
        let deadline = event.sentAt.addingTimeInterval(Self.retention)
        let hasCapacity = seen.count < 16_384

        if case .bind(let code, let notify) = event.command {
            guard hasCapacity, code.utf8.count == 10, let index = challenges.firstIndex(where: {
                $0.scope.key == key && $0.expires > now && $0.issued.timeIntervalSince(event.sentAt) < 1 &&
                $0.digest == key.marker(code)
            }) else { return denied }
            seen[marker] = deadline
            let challenge = challenges.remove(at: index)
            let id = UUID()
            proposals[id] = .init(id: id, scope: challenge.scope, peer: event.peer, consent: notify, expires: challenge.expires)
            return .init(event: event.id, status: "pending", id: nil, authority: id)
        }
        // A platform timestamp equal to the cutover cannot establish which
        // generation received it (especially with whole-second timestamps).
        guard let binding = bindings.values.first(where: { $0.scope.key == key && $0.peer == event.peer }),
              event.sentAt > binding.since else { return denied }
        switch event.command {
        case .bind: return denied
        case .deliver(let text):
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  text.utf8.count <= 16_384, !text.contains("\0") else { return denied }
            guard hasCapacity, messages.count < 512 else { return denied }
            seen[marker] = deadline
            let id = UUID()
            messages[id] = .init(id: id, binding: binding.id, event: event.id, received: now,
                                 expires: event.sentAt.addingTimeInterval(Self.retention), text: text)
            return .init(event: event.id, status: "received", id: id, authority: binding.id)
        case .receipt(let id):
            guard hasCapacity, let message = messages[id], message.binding == binding.id, message.expires > now else { return denied }
            seen[marker] = deadline
            return .init(event: event.id, status: "received", id: id, authority: binding.id)
        case .unsubscribe:
            if hasCapacity { seen[marker] = deadline }
            bindings[binding.id]?.consent = false
            outbox.prune(bindings: bindings, now: now)
            return .init(event: event.id, status: "unsubscribed", id: nil, authority: binding.id)
        }
    }

    func canAcknowledge(_ event: BotEvent, receipt: BotReceipt, key: BotKey, now: Date) -> Bool {
        guard receipt.event == event.id, let authority = receipt.authority,
              let end = seen[key.marker(event.id)], end > now else { return false }
        if receipt.status == "pending" {
            guard let item = proposals[authority] else { return false }
            return item.scope.key == key && item.peer == event.peer && item.expires > now
        }
        guard let binding = bindings[authority], binding.peer == event.peer, binding.scope.key == key,
              event.sentAt > binding.since else { return false }
        if receipt.status == "unsubscribed" { return !binding.consent }
        guard receipt.status == "received", let id = receipt.id, let message = messages[id] else { return false }
        return message.binding == binding.id && message.expires > now
    }
}
