import AidesCore
import Foundation

struct DiscordAPI: Sendable {
    typealias Check = @Sendable () async throws -> Void
    static let origin = "https://discord.com"
    let bot: String
    let transport: ServiceTransport
    let check: Check
    private let token: String
    private let endpoint: ServiceEndpoint

    init(bot: String, token: String, transport: ServiceTransport, check: @escaping Check) throws {
        guard BotKey.validID(bot), token.wholeMatch(of: /[a-zA-Z0-9._-]{24,256}/) != nil
        else { throw BotPumpFailure.paused }
        self.bot = bot
        self.token = token
        self.transport = transport
        self.check = check
        endpoint = try ServiceEndpoint(official: Self.origin + "/api/v10")
    }

    func login(resuming: DiscordCursor?) -> CJ {
        if let resuming {
            return .object(["op": .int(6), "d": .object(["token": .string(token),
                "session_id": .string(resuming.session), "seq": .int(resuming.sequence)])])
        }
        return .object(["op": .int(2), "d": .object(["token": .string(token),
            "intents": .int(0), "properties": .object(["os": .string("macOS"),
                "browser": .string("Aides"), "device": .string("Aides")])])])
    }

    func decode(_ data: Data) throws -> CJ {
        guard let value = try? ComponentJSONDocument.decode(data, path: "discord",
            unsignedNumberKeys: ["op", "s", "context", "type", "version", "heartbeat_interval"]),
              !value.containsCredential(token) else { throw ComponentAdapterError.invalid }
        return value
    }

    private func request(_ path: String, method: String = "GET", body: CJ? = nil,
                         authenticated: Bool = true, timeout: Int = 10,
                         beforeWrite: @escaping Check = {}) async throws -> ServiceResponse {
        let url = try endpoint.validate(Self.origin + "/api/v10/" + path)
        var headers = ["Accept": "application/json"]
        if authenticated { headers["Authorization"] = "Bot " + token }
        if body != nil { headers["Content-Type"] = "application/json" }
        guard body?.containsCredential(token) != true, !path.contains(token) else {
            throw ComponentAdapterError.denied
        }
        try Task.checkCancellation()
        try await check()
        let response = try await transport.send(endpoint, url: url, method: method, headers: headers,
            body: try body.map { try JSONEncoder().encode($0) }, limit: 1 << 20, timeout: timeout,
            beforeWrite: {
                try await check()
                try await beforeWrite()
            })
        try await check()
        try Task.checkCancellation()
        guard response.body.range(of: Data(token.utf8)) == nil,
              !response.headers.values.contains(where: { $0.contains(token) })
        else { throw ComponentAdapterError.invalid }
        if response.status == 429 { throw BotPumpFailure.retry(seconds: Self.delay(response)) }
        return response
    }

    static func delay(_ response: ServiceResponse) -> Int {
        var delay = response.retryAfter ?? 0
        if let json = try? ComponentJSONDocument.decode(response.body, path: "discord"),
           case .number(let seconds) = json["retry_after"], seconds > 0 {
            delay = max(delay, Int(exactly: seconds.rounded(.up)) ?? Int.max)
        }
        return delay > 0 ? delay : 30
    }

    private func read(_ path: String) async throws -> CJ {
        let response = try await request(path)
        if response.status == 401 || response.status == 403 { throw BotPumpFailure.paused }
        guard response.status == 200 else { throw ComponentAdapterError.unavailable }
        return try decode(response.body)
    }

    func verify() async throws {
        let user = try await read("users/@me")
        guard user["bot"] == .bool(true), user["id"] == .string(bot) else { throw BotPumpFailure.paused }
        let app = try await read("applications/@me")
        guard app["id"] == .string(bot) else { throw BotPumpFailure.paused }
        guard app["interactions_endpoint_url"] == nil || app["interactions_endpoint_url"] == .null
        else { throw BotPumpFailure.conflict }
    }

    func requireIdentifyBudget() async throws {
        let data = try await read("gateway/bot")
        guard data["url"] == .string("wss://gateway.discord.gg/") || data["url"] == .string("wss://gateway.discord.gg"),
              data["shards"] == .int(1), let limit = data["session_start_limit"],
              let remaining = limit["remaining"]?.intValue, remaining >= 0
        else { throw BotPumpFailure.paused }
        // Exhausting the daily identify limit invalidates the bot token.
        if remaining <= 1 {
            guard let ms = limit["reset_after"]?.intValue, (1...604_800_000).contains(ms) else {
                throw BotPumpFailure.paused
            }
            throw BotPumpFailure.retry(seconds: (ms + 999) / 1000)
        }
    }

    private static let mentions = CJ.object(["parse": .array([])])

    /// No Bot authorization header on interaction webhook paths. Only send a
    /// private deferral before commit. The follow-up has no free text field.
    func deferResponse(_ item: DiscordInteraction) async throws -> Bool {
        guard item.within(3) else { return false }
        let body = CJ.object(["type": .int(5), "data": .object(["flags": .int(64)])])
        let response = try await request("interactions/\(item.event.id)/\(item.token)/callback",
            method: "POST", body: body, authenticated: false, timeout: 2) {
                guard item.within(3) else { throw ComponentAdapterError.denied }
            }
        return response.status == 204
    }

    func acknowledge(_ item: DiscordInteraction, receipt: BotReceipt, authorize: @escaping Check) async throws {
        guard item.within(900), item.event.id == receipt.event else { return }
        let status: String
        switch (receipt.status, receipt.id) {
        case ("received", let id?): status = "received " + id.uuidString
        case ("unsubscribed", nil), ("pending", nil): status = receipt.status
        default: return
        }
        let body = CJ.object(["content": .string(status), "allowed_mentions": Self.mentions])
        let result = try await request("webhooks/\(bot)/\(item.token)/messages/@original",
            method: "PATCH", body: body, authenticated: false, timeout: 4) {
                try await authorize()
                guard item.within(900) else { throw ComponentAdapterError.denied }
            }
        guard result.status == 200 else { throw ComponentAdapterError.failed }
    }

    /// Only the guild text channel named in the approved binding. Verify
    /// membership of both the subscriber and bot just before the final write.
    func send(_ text: String, to peer: BotPeer, beforeWrite: @escaping Check) async throws -> BotDeliveryResult {
        guard let guild = peer.guild, BotKey.validID(guild), BotKey.validID(peer.chat),
              BotKey.validID(peer.sender), peer.sender != bot, (1...1000).contains(text.utf8.count),
              text.rangeOfCharacter(from: .controlCharacters) == nil,
              !text.contains(where: { $0.isNewline || "@<>＠".contains($0) }) else { throw ComponentAdapterError.denied }
        do {
            try await verify()
            let server = try await read("guilds/" + guild)
            let member = "guilds/\(guild)/members/"
            let me = try await read(member + bot)
            let user = try await read(member + peer.sender)
            let channel = try await read("channels/" + peer.chat)
            try DiscordPermissions.authorize(peer: peer, bot: bot, guild: server, channel: channel,
                                             botMember: me, recipient: user)
            let response = try await request("channels/\(peer.chat)/messages", method: "POST",
                body: .object(["content": .string(text), "flags": .int(4), "allowed_mentions": Self.mentions]),
                beforeWrite: beforeWrite)
            if [400, 401, 403, 404].contains(response.status) { return .refused }
            guard response.status == 200, let message = try? decode(response.body),
                  let id = message["id"]?.stringValue, BotKey.validID(id),
                  message["channel_id"] == .string(peer.chat), message["author"]?["id"] == .string(bot),
                  message["author"]?["bot"] == .bool(true), message["webhook_id"] == nil,
                  message["guild_id"].map({ $0 == .string(guild) }) ?? true,
                  message["content"]?.stringValue?.utf8.elementsEqual(text.utf8) == true
            else { return .unknown }
            return .accepted(messageID: id)
        } catch BotPumpFailure.retry(let seconds) { return .rateLimited(seconds: seconds) }
    }
}
