import AidesCore
import Foundation

/// A connector can remain valid when a person unbinds, a message is deleted,
/// or a subscription is withdrawn. These in-memory pins follow the narrower
/// grants. They never contain the message, destination, token or short code.
struct BotPageAccess: Sendable {
    enum Page: Sendable { case inbox, outbox }
    private struct Revisions: Sendable {
        var inbox: UUID?
        var outbox: UUID?
    }
    private var revisions: [UUID: Revisions] = [:]
    private var challenges: [UUID: BotChallenge] = [:]
    private var bindings: [UUID: UUID] = [:]

    /// Creating a challenge or accepting a proposal changes the inbox itself.
    /// Validate the newly issued handle, not the pre-write inbox revision.
    func permits(_ result: CJ, operation: String, connector: UUID, now: Date) -> Bool {
        switch operation {
        case "bindcode":
            guard let challenge = challenges[connector], challenge.expires > now,
                  let code = result["code"]?.stringValue else { return false }
            return challenge.digest == challenge.scope.key.marker(code)
        case "confirm":
            guard let id = result["binding"]?.uuid else { return false }
            return bindings[id] == connector
        default: return true
        }
    }

    func revision(_ page: Page, connector: UUID) -> UUID? {
        switch page {
        case .inbox: revisions[connector]?.inbox
        case .outbox: revisions[connector]?.outbox
        }
    }

    /// A change to the transport cursor, status or an unrelated Area must
    /// not discard an approved page. Advance only on a loss of authority.
    mutating func retire(from old: BotLedger, to new: BotLedger) {
        challenges.removeAll(keepingCapacity: true)
        for item in new.challenges {
            if let connector = item.scope.connector { challenges[connector] = item }
        }
        bindings = new.bindings.compactMapValues { $0.scope.connector }
        var inbox = Set<UUID>(), outbox = Set<UUID>()
        for (id, binding) in old.bindings {
            guard let connector = binding.scope.connector else { continue }
            let current = new.bindings[id]
            if current?.scope != binding.scope || current?.peer != binding.peer ||
                current?.consent != binding.consent || current?.muted != binding.muted {
                inbox.insert(connector)
                outbox.insert(connector)
            }
        }
        for (id, message) in old.messages where new.messages[id] == nil {
            if let connector = old.bindings[message.binding]?.scope.connector { inbox.insert(connector) }
        }
        for (id, proposal) in old.proposals where new.proposals[id] == nil {
            if let connector = proposal.scope.connector { inbox.insert(connector) }
        }
        for challenge in old.challenges where !new.challenges.contains(where: { $0.digest == challenge.digest }) {
            if let connector = challenge.scope.connector { inbox.insert(connector) }
        }
        for (id, rule) in old.outbox.subscriptions where new.outbox.subscriptions[id] == nil {
            if let connector = old.bindings[rule.binding]?.scope.connector { outbox.insert(connector) }
        }
        for (key, delivery) in old.outbox.deliveries where new.outbox.deliveries[key] == nil {
            if let connector = old.bindings[delivery.binding]?.scope.connector { outbox.insert(connector) }
        }
        for connector in inbox { revisions[connector, default: Revisions()].inbox = UUID() }
        for connector in outbox { revisions[connector, default: Revisions()].outbox = UUID() }
    }
}

struct BotPagePin: Sendable {
    private let connector: UUID
    private let page: BotPageAccess.Page
    private let revision: UUID?

    init?(entry: String, connector: UUID, operation: String, access: BotPageAccess) {
        guard entry == "discord" || entry == "telegram" else { return nil }
        switch operation {
        case "inbox", "reply": page = .inbox
        case "outbox", "notify", "subscribe": page = .outbox
        default: return nil
        }
        self.connector = connector
        revision = access.revision(page, connector: connector)
    }

    func valid(in access: BotPageAccess) -> Bool {
        access.revision(page, connector: connector) == revision
    }
}

extension ServiceDisplayUse {
    /// Even if the periodic cleanup has not run, a one-shot result never
    /// lives longer than the first item it would disclose.
    func pageDeadline(_ result: CJ) -> Date {
        guard let profile = operation["execution"]?["profile"]?["id"]?.stringValue,
              profile == "discord" || profile == "telegram" else { return grant.expiresAt }
        var deadline = grant.expiresAt
        func constrain(_ value: CJ?, plus interval: TimeInterval = 0) {
            guard let seconds = value?.intValue else { deadline = .distantPast; return }
            deadline = min(deadline, Date(timeIntervalSince1970: Double(seconds) + interval))
        }
        switch operation["id"]?.stringValue {
        case "inbox":
            for key in ["messages", "proposals"] {
                for item in result[key]?.list ?? [] { constrain(item["expires"]) }
            }
        case "outbox":
            for item in result["subscriptions"]?.list ?? [] { constrain(item["expiresAt"]) }
            for item in result["deliveries"]?.list ?? [] { constrain(item["updatedAt"], plus: BotLedger.retention) }
        case "bindcode": constrain(result["expires"])
        case "subscribe": constrain(result["expiresAt"])
        default: break
        }
        return deadline
    }
}
