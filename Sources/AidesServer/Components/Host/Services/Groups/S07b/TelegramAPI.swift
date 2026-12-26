import AidesCore
import Foundation

/// The bot token is a path segment. Only these four HTTPS POSTs exist, and
/// neither the URL nor provider error text is returned to any caller.
struct TelegramAPI: Sendable {
    static let origin = "https://api.telegram.org"
    private enum Method: String { case getMe, getWebhookInfo, getUpdates, sendMessage }
    private let token: String
    private let bot: Int
    private let endpoint: ServiceEndpoint
    private let transport: ServiceTransport
    private let check: @Sendable () async throws -> Void

    init(subject: String, token: String, transport: ServiceTransport,
         check: @escaping @Sendable () async throws -> Void) throws {
        guard let id = Int(subject), String(id) == subject, TelegramBatch.validID(id),
              token.hasPrefix(subject + ":"), token.wholeMatch(of: /[1-9][0-9]{0,15}:[A-Za-z0-9_-]{20,128}/) != nil
        else { throw BotPumpFailure.paused }
        self.bot = id
        self.token = token
        self.endpoint = try ServiceEndpoint(official: Self.origin)
        self.transport = transport
        self.check = check
    }

    private func call(_ method: Method, _ fields: [String:CJ] = [:],
                      beforeWrite: @escaping @Sendable () async throws -> Void = {}) async throws -> CJ {
        let url = try endpoint.validate(Self.origin + "/bot" + token + "/" + method.rawValue)
        let polling = method == .getUpdates
        let body = try JSONEncoder().encode(CJ.object(fields))
        guard body.count <= 8192, body.range(of: Data(token.utf8)) == nil else { throw ComponentAdapterError.denied }
        try Task.checkCancellation()
        try await check()
        let response = try await transport.send(endpoint, url: url, method: "POST",
            headers: ["Content-Type":"application/json","Accept":"application/json"],
            body: body, limit: polling ? 2 << 20 : 64 << 10, timeout: polling ? 40 : 15,
            beforeWrite: {
                try await check()
                try await beforeWrite()
            })
        try await check()
        try Task.checkCancellation()
        return try Self.result(response, token: token)
    }

    static func result(_ response: ServiceResponse, token: String) throws -> CJ {
        guard let doc = try? ComponentJSONDocument.decode(response.body, path: "telegram",
                  unsignedNumberKeys:["update_id","message_id","date","error_code","retry_after"]),
              !doc.containsCredential(token), !response.headers.values.contains(where:{ $0.contains(token) })
        else { throw ComponentAdapterError.invalid }
        if response.status == 200, doc["ok"] == .bool(true), doc["error_code"] == nil,
           let value = doc["result"] { return value }
        guard doc["ok"] == .bool(false), doc["result"] == nil,
              doc["error_code"]?.intValue == response.status else { throw ComponentAdapterError.invalid }
        switch response.status {
        case 401,403,404: throw BotPumpFailure.paused
        case 409: throw BotPumpFailure.conflict
        case 429:
            let delay = max(response.retryAfter ?? 0, doc["parameters"]?["retry_after"]?.intValue ?? 0)
            guard delay <= 86_400 else { throw BotPumpFailure.paused }
            throw BotPumpFailure.retry(seconds: delay > 0 ? delay : 30)
        case 400: throw ComponentAdapterError.failed
        default: throw ComponentAdapterError.unavailable
        }
    }

    func verify(checkWebhook: Bool) async throws {
        let identity = try await call(.getMe)
        guard identity["id"]?.intValue == bot, identity["is_bot"] == .bool(true) else {
            throw BotPumpFailure.paused
        }
        if checkWebhook {
            let info = try await call(.getWebhookInfo)
            guard info["url"] == .string("") else { throw BotPumpFailure.conflict }
        }
    }

    func poll(_ cursor: TelegramCursor, draining: Bool) async throws -> TelegramBatch {
        var fields: [String:CJ] = [
            "timeout":.number(draining ? 1 : 25), "limit":.number(Double(TelegramBatch.limit)),
            "allowed_updates":.array([.string("message")])
        ]
        if let offset = cursor.offset { fields["offset"] = .number(Double(offset)) }
        let updates = try await call(.getUpdates,fields)
        return try TelegramBatch(updates, now:Int(Date.now.timeIntervalSince1970))
    }

    /// No automatic retry, business connection, parse mode, paid broadcast,
    /// topic, media, bot command, automatic mention or link preview.
    func send(_ text: String, to peer: BotPeer,
              beforeWrite: @escaping @Sendable () async throws -> Void) async throws -> BotDeliveryResult {
        guard peer.guild == nil, peer.sender == peer.chat, let destination = Int(peer.sender),
              TelegramBatch.validID(destination), String(destination) == peer.sender, destination != bot,
              (1...1000).contains(text.utf8.count),
              !text.contains(where: { $0.isNewline || "@＠<>".contains($0) }),
              text.rangeOfCharacter(from:.controlCharacters) == nil else { throw ComponentAdapterError.denied }
        let fields: [String:CJ] = [
            "chat_id":.number(Double(destination)), "text":.string(text), "protect_content":.bool(true),
            "link_preview_options":.object(["is_disabled":.bool(true)])
        ]
        do {
            let message = try await call(.sendMessage, fields, beforeWrite:beforeWrite)
            return Self.receipt(message, destination:destination, bot:bot, text:text)
        } catch BotPumpFailure.retry(let seconds) { return .rateLimited(seconds:seconds) }
        catch BotPumpFailure.paused, ComponentAdapterError.failed { return .refused }
    }

    static func receipt(_ message: CJ, destination: Int, bot: Int, text: String) -> BotDeliveryResult {
        guard let id = message["message_id"]?.intValue, id > 0, id <= 2_147_483_647,
              message["from"]?["id"]?.intValue == bot, message["from"]?["is_bot"] == .bool(true),
              message["chat"]?["type"] == .string("private"), message["chat"]?["id"]?.intValue == destination,
              message["business_connection_id"] == nil, message["message_thread_id"] == nil,
              message["text"]?.stringValue?.utf8.elementsEqual(text.utf8) == true else { return .unknown }
        return .accepted(messageID:String(id))
    }
}
