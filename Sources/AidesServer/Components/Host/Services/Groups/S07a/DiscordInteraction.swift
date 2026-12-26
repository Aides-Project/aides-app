import AidesCore
import Foundation

/// Only application command interactions from an authenticated Gateway
/// dispatch. Never interpret message content, forwarded commands or edits.
struct DiscordInteraction: Sendable {
    let event: BotEvent
    let token: String

    init?(_ payload: CJ, bot: String, now: Date) {
        guard payload["application_id"] == .string(bot), payload["type"] == .int(2),
              payload["version"] == .int(1), payload["message"] == nil,
              let id = payload["id"]?.stringValue, BotKey.validID(id), let snowflake = UInt64(id),
              let ticket = payload["token"]?.stringValue,
              ticket.wholeMatch(of: /[a-zA-Z0-9._=-]{16,512}/) != nil,
              let channel = payload["channel"], let chat = channel["id"]?.stringValue, BotKey.validID(chat),
              payload["channel_id"].map({ $0 == .string(chat) }) ?? true,
              let owners = payload["authorizing_integration_owners"]?.objectValue,
              let data = payload["data"], data["type"] == .int(1),
              let commandID = data["id"]?.stringValue, BotKey.validID(commandID)
        else { return nil }

        let sent = Date(timeIntervalSince1970: Double((snowflake >> 22) + 1_420_070_400_000) / 1000)
        guard sent <= now, now.timeIntervalSince(sent) < 86_400 else { return nil }
        let sender: String, guild: String?
        switch payload["context"] {
        case .number(1): // DM with the app's own bot only.
            guard channel["type"] == .int(1), payload["guild_id"] == nil, payload["guild"] == nil,
                  payload["member"] == nil, let user = Self.person(payload["user"]),
                  owners["1"] == .string(user) else { return nil }
            sender = user
            guild = nil
        case .number(0):
            guard channel["type"] == .int(0), let server = payload["guild_id"]?.stringValue,
                  BotKey.validID(server), payload["guild"].map({ $0["id"] == .string(server) }) ?? true,
                  channel["guild_id"].map({ $0 == .string(server) }) ?? true,
                  payload["user"] == nil, let user = Self.person(payload["member"]?["user"]),
                  owners["0"] == .string(server) || owners["1"] == .string(user) else { return nil }
            sender = user
            guild = server
        default: return nil
        }
        guard sender != bot, let command = Self.parse(data),
              !data.containsCredential(ticket) else { return nil }
        switch command {
        case .bind(_, true):
            // A user-installed app alone cannot post proactively.
            guard let guild, owners["0"] == .string(guild),
                  let bits = payload["app_permissions"]?.stringValue.flatMap(UInt64.init),
                  bits & 3072 == 3072 else { return nil }
        case .deliver:
            // A replay can be committed without a callback. Do not revive
            // expired submissions. Unsubscribe still works on delayed replay.
            guard now.timeIntervalSince(sent) < 900 else { return nil }
        default: break
        }
        self.token = ticket
        event = .init(id: id, peer: .init(sender: sender, chat: chat, guild: guild),
                      sentAt: sent, command: command)
    }

    func within(_ seconds: TimeInterval, now: Date = .now) -> Bool {
        let age = now.timeIntervalSince(event.sentAt)
        return age >= 0 && age < seconds
    }

    private static func person(_ value: CJ?) -> String? {
        guard let user = value, let id = user["id"]?.stringValue, BotKey.validID(id),
              (user["bot"] ?? .bool(false)) == .bool(false),
              (user["system"] ?? .bool(false)) == .bool(false) else { return nil }
        return id
    }

    private static func parse(_ data: CJ) -> BotCommand? {
        guard let options = (data["options"] ?? .array([])).arrayValue, options.count <= 2 else { return nil }
        var args = [String:CJ]()
        for option in options {
            guard let name = option["name"]?.stringValue, let value = option["value"],
                  option.objectValue?.count == 3, args[name] == nil,
                  (name == "notify" ? option["type"] == .int(5) && value.boolValue != nil
                                   : option["type"] == .int(3) && value.stringValue != nil)
            else { return nil }
            args[name] = value
        }
        switch data["name"] {
        case .string("bind"):
            guard let code = args["code"]?.stringValue,
                  code.wholeMatch(of: /[A-HJ-NP-Z2-9]{10}/) != nil,
                  args.count == 1 || args["notify"] != nil else { return nil }
            return .bind(code: code, notify: args["notify"]?.boolValue ?? false)
        case .string("deliver"):
            guard args.count == 1, let text = args["text"]?.stringValue,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !text.contains("\0"),
                  text.utf16.count <= 4000 else { return nil }
            return .deliver(text)
        case .string("receipt"):
            guard args.count == 1, let id = args["id"]?.uuid else { return nil }
            return .receipt(id)
        case .string("unsubscribe") where args.isEmpty: return .unsubscribe
        default: return nil
        }
    }
}
