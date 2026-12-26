import AidesCore
import Foundation

enum GroupS07b: ServiceAdapter {
    static let routes = BotChannel.routes(profile:"telegram", origin:TelegramAPI.origin)
                      + BotOutbox.routes(profile:"telegram", origin:TelegramAPI.origin)
                      + [BotChannel.statusRoute(profile: "telegram", origin: TelegramAPI.origin)]

    private static func requireAccount(_ account: HostAccount) throws {
        guard account.method == "token", account.entry == "telegram", account.declaration == "telegram",
              account.origin == TelegramAPI.origin, account.endpoint == nil, !account.privateNetwork,
              !account.expired, account.scopes.contains("bot.receive"),
              account.scopes.isSubset(of:["bot.receive","bot.send"]) else { throw ComponentAdapterError.denied }
    }

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let account = try session.principal(), request = session.request
        try requireAccount(account)
        try session.route.requirePurposes(request.purposeGrant)
        guard request.binding.entry == "telegram", request.selector == "telegram",
              request.settings["resources"] == .array([.string("telegram")]),
              request.profile == "telegram", request.capability == "service",
              session.route.origin == TelegramAPI.origin, session.route.action == request.action,
              request.operation["id"] == .string(session.route.operation),
              request.input["resource"] == .string("telegram"), session.route.profile == "telegram",
              case .specialized = session.route.endpoint, session.route.scopes.isSubset(of:account.scopes)
        else { throw ComponentAdapterError.denied }

        if session.route.operation == "status" { return try await BotChannel.widget(session) }
        guard request.caller == "view" else { throw ComponentAdapterError.denied }
        if BotChannel.operations.contains(session.route.operation) {
            if session.route.operation == "bindcode" {
                do {
                    let api = try await client(session,account)
                    try await api.verify(checkWebhook:true)
                } catch BotPumpFailure.conflict { throw ComponentAdapterError.conflict }
                catch BotPumpFailure.paused { throw ComponentAdapterError.denied }
                catch { throw ComponentAdapterError.unavailable }
            }
            return try await BotChannel.execute(session)
        }
        guard session.route.scopes.contains("bot.send") else { throw ComponentAdapterError.denied }
        return try await BotOutbox.execute(session) { peer, text, beforeWrite in
            let api = try await client(session,account)
            try await api.verify(checkWebhook:true)
            return try await api.send(text, to:peer, beforeWrite:beforeWrite)
        }
    }

    private static func client(_ session: ServiceSession, _ account: HostAccount) async throws -> TelegramAPI {
        let secret = try await session.request.accountSecret(account, requiring:session.route.scopes)
        session.protectCredential(secret, authorization:nil)
        return try TelegramAPI(subject:account.subject, token:secret, transport:session.transport) {
            try await session.check()
            try session.route.requirePurposes(session.request.purposeGrant)
            guard try await session.request.accountSecret(account, requiring:session.route.scopes) == secret
            else { throw ComponentAdapterError.denied }
        }
    }

    /// Run only under BotChannel.consume's exclusive host lease. A failed
    /// commit or cancellation cannot acknowledge the batch to Telegram.
    static func receive(_ receiver: BotReceiver) async throws {
        let account = receiver.account
        try requireAccount(account)
        try await receiver.check()
        let vault = HostAccountVault(host:receiver.host)
        let secret = try vault.read(account)
        guard !secret.expired, secret.refreshPending != true else { throw BotPumpFailure.paused }
        let api = try TelegramAPI(subject:account.subject,token:secret.access,transport:ServiceTransport()) {
            try await receiver.check()
            let live = try vault.read(account)
            guard !live.expired, live.refreshPending != true, live.version == secret.version,
                  live.access == secret.access else { throw BotPumpFailure.paused }
        }
        try await run(api, receiver:receiver)
    }

    static func run(_ api: TelegramAPI, receiver: BotReceiver) async throws {
        try await api.verify(checkWebhook:true)
        var draining = true
        while true {
            try await receiver.check()
            let cursor = TelegramCursor(try await receiver.checkpoint(), now:Int(Date.now.timeIntervalSince1970))
            let batch = try await api.poll(cursor,draining:draining)
            try await receiver.check()
            if let checkpoint = cursor.checkpoint(maximum:batch.maximum,now:Int(Date.now.timeIntervalSince1970)) {
                let receipts = try await receiver.commit(batch.events,checkpoint:checkpoint)
                for event in batch.events {
                    guard let receipt = receipts.first(where:{ $0.event == event.id }),
                          let text = TelegramBatch.acknowledgement(event,receipt),
                          try await receiver.canAcknowledge(event,receipt:receipt) else { continue }
                    let result = try await api.send(text,to:event.peer) {
                        guard try await receiver.canAcknowledge(event,receipt:receipt)
                        else { throw ComponentAdapterError.denied }
                    }
                    // The receipt is never retried, even if the reply was lost.
                    if case .rateLimited(let seconds) = result { throw BotPumpFailure.retry(seconds:seconds) }
                }
            }
            if draining, batch.maximum == nil {
                // A pending unsubscribe must take effect before notifications.
                try await receiver.status("ready",gap:cursor.gap)
                draining = false
            }
        }
    }
}
