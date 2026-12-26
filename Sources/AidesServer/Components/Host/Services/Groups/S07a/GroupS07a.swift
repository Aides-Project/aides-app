import AidesCore
import Foundation

enum GroupS07a: ServiceAdapter {
    static let routes = BotChannel.routes(profile: "discord", origin: DiscordAPI.origin)
                      + BotOutbox.routes(profile: "discord", origin: DiscordAPI.origin)
                      + [BotChannel.statusRoute(profile: "discord", origin: DiscordAPI.origin)]

    private static func requireAccount(_ account: HostAccount) throws {
        guard account.method == "token", account.entry == "discord", account.declaration == "discord",
              account.origin == DiscordAPI.origin, !account.expired, !account.privateNetwork, account.endpoint == nil,
              BotKey.validID(account.subject), account.scopes.contains("bot.receive"),
              account.scopes.isSubset(of: ["bot.receive", "bot.send"]) else { throw ComponentAdapterError.denied }
    }

    static func execute(_ session: ServiceSession) async throws -> CJ {
        try session.route.requirePurposes(session.request.purposeGrant)
        let account = try session.principal(), request = session.request
        try requireAccount(account)
        guard request.binding.entry == "discord", request.selector == "discord",
              request.input["resource"] == .string("discord"), session.route.profile == "discord",
              case .specialized = session.route.endpoint, session.route.scopes.isSubset(of: account.scopes)
        else { throw ComponentAdapterError.denied }
        if session.route.operation == "status" { return try await BotChannel.widget(session) }
        guard request.caller == "view" else { throw ComponentAdapterError.denied }
        if BotChannel.operations.contains(session.route.operation) {
            if session.route.operation == "bindcode" {
                do { try await client(session, account).verify() }
                catch BotPumpFailure.conflict { throw ComponentAdapterError.conflict }
                catch BotPumpFailure.paused { throw ComponentAdapterError.denied }
                catch { throw ComponentAdapterError.unavailable }
            }
            return try await BotChannel.execute(session)
        }
        guard session.route.scopes.contains("bot.send") else { throw ComponentAdapterError.denied }
        return try await BotOutbox.execute(session) { target, text, beforeWrite in
            try await client(session, account).send(text, to: target, beforeWrite: beforeWrite)
        }
    }

    private static func client(_ session: ServiceSession, _ account: HostAccount) async throws -> DiscordAPI {
        let secret = try await session.request.accountSecret(account, requiring: session.route.scopes)
        session.protectCredential(secret, authorization: nil)
        return try DiscordAPI(bot: account.subject, token: secret, transport: session.transport) {
            try await session.check()
            try session.route.requirePurposes(session.request.purposeGrant)
            guard try await session.request.accountSecret(account, requiring: session.route.scopes) == secret
            else { throw ComponentAdapterError.denied }
        }
    }

    static func receive(_ receiver: BotReceiver) async throws {
        let account = receiver.account
        try requireAccount(account)
        try await receiver.check()
        let vault = HostAccountVault(host: receiver.host)
        let secret = try vault.read(account)
        guard !secret.expired, secret.refreshPending != true else { throw BotPumpFailure.paused }
        let api = try DiscordAPI(bot: account.subject, token: secret.access, transport: .init()) {
            try await receiver.check()
            let active = try vault.read(account)
            guard !active.expired, active.refreshPending != true, active.access == secret.access,
                  active.version == secret.version else { throw BotPumpFailure.paused }
        }
        try await DiscordGateway.run(api, receiver: receiver)
    }
}
