import AidesCore
import Foundation

enum BotChannelAction: String, CaseIterable {
    case inbox, bindcode, confirm, mute, unbind, dismiss, outbox, subscribe, unsubscribe, notify, reply

    var action: String {
        switch self {
        case .inbox, .outbox: "read"
        case .bindcode: "create"
        case .confirm, .mute, .subscribe, .unsubscribe: "update"
        case .unbind, .dismiss: "delete"
        case .notify, .reply: "send"
        }
    }

    var effects: [String] { [action == "send" ? "create" : action, "outbound"].sorted() }
    var outbound: Bool { [.outbox, .subscribe, .unsubscribe, .notify, .reply].contains(self) }
}

enum BotChannelEvent: String, CaseIterable {
    case project = "project.completed", task = "task.completed", failure = "task.failed"

    func body(_ template: String) -> String? {
        switch (self, template) {
        case (.project, "status.en"): "Project completed."
        case (.project, "status.zh"): "项目已完成。"
        case (.task, "status.en"): "Task completed."
        case (.task, "status.zh"): "任务已完成。"
        case (.failure, "status.en"): "Task failed."
        case (.failure, "status.zh"): "任务失败。"
        default: nil
        }
    }
}

/// Private page projection. Never evaluate text as markup, a command, a
/// template, a reply draft or a model reference. No durable client copy.
struct BotChannelData {
    typealias JSON = ComponentJSON
    let platform: String
    let area: String
    private(set) var code: JSON?
    private(set) var inbox: JSON?
    private(set) var outbox: JSON?
    private(set) var lastDelivery: JSON?
    private(set) var refreshID = UUID()

    var bindings: [JSON] { inbox?.items("bindings") ?? [] }
    var messages: [JSON] { inbox?.items("messages") ?? [] }
    var proposals: [JSON] { inbox?.items("proposals") ?? [] }
    var subscriptions: [JSON] { outbox?.items("subscriptions") ?? [] }
    var deliveries: [JSON] { outbox?.items("deliveries") ?? [] }
    var ready: Bool { inbox?.text("status") == "ready" }

    init(platform: String, area: String) {
        self.platform = platform
        self.area = area
    }

    static func validID(_ value: String) -> Bool {
        guard value.utf8.count <= 20, let id = UInt64(value), id > 0 else { return false }
        return value == String(id)
    }

    private func peer(_ row: JSON, bot: String) -> Bool {
        let sender = row.text("sender"), chat = row.text("chat"), guild = row.text("guild")
        guard Self.validID(sender), sender != bot, Self.validID(chat), row["consent"]?.boolValue != nil else { return false }
        return platform == "telegram" ? guild.isEmpty && sender == chat :
            platform == "discord" && (guild.isEmpty || Self.validID(guild))
    }

    func target(_ row: JSON) -> JSON? {
        bindings.first { $0.fieldID == row.text("binding") &&
            $0["sender"] == row["sender"] && $0["chat"] == row["chat"] && $0.text("guild") == row.text("guild") }
    }

    func eligible(_ target: JSON) -> Bool {
        bindings.contains(target) && target.flag("consent") && target["muted"] == .bool(false) &&
            (platform == "telegram" || !target.text("guild").isEmpty)
    }

    func destinations(_ event: BotChannelEvent) -> [JSON] {
        guard ready else { return [] }
        return subscriptions.filter { $0.text("event") == event.rawValue && ($0["expiresAt"]?.intValue ?? 0) > Self.now }
    }

    static var now: Int { Int(Date.now.timeIntervalSince1970) }

    func needsPruning(now: Int) -> Bool {
        if let code, (code["expires"]?.intValue ?? 0) <= now { return true }
        if let lastDelivery, (lastDelivery["updatedAt"]?.intValue ?? 0) <= now - 86_400 { return true }
        return messages.contains { ($0["expires"]?.intValue ?? 0) <= now } ||
            proposals.contains { ($0["expires"]?.intValue ?? 0) <= now } ||
            subscriptions.contains { ($0["expiresAt"]?.intValue ?? 0) <= now } ||
            deliveries.contains { ($0["updatedAt"]?.intValue ?? 0) <= now - 86_400 }
    }

    mutating func prune(now: Int = Self.now) {
        if (code?["expires"]?.intValue ?? 0) <= now { code = nil }
        if let inbox {
            let rows = messages.filter { ($0["expires"]?.intValue ?? 0) > now }
            let active = proposals.filter { ($0["expires"]?.intValue ?? 0) > now }
            if rows.count != messages.count || active.count != proposals.count {
                self.inbox = inbox.updating("messages", .array(rows)).updating("proposals", .array(active))
            }
        }
        if let outbox {
            let active = subscriptions.filter { ($0["expiresAt"]?.intValue ?? 0) > now }
            let rows = deliveries.filter { ($0["updatedAt"]?.intValue ?? 0) > now - 86_400 }
            if active.count != subscriptions.count || rows.count != deliveries.count {
                self.outbox = outbox.updating("subscriptions", .array(active)).updating("deliveries", .array(rows))
            }
        }
        if (lastDelivery?["updatedAt"]?.intValue ?? 0) <= now - 86_400 { lastDelivery = nil }
    }

    mutating func accept(_ value: JSON, for operation: BotChannelAction, input: JSON, approval: JSON) throws {
        let invalid = ServerError.invalidResponse
        switch operation {
        case .bindcode:
            guard value.text("area") == area, Self.validID(value.text("bot")),
                  value.text("code").wholeMatch(of: /[A-HJ-NP-Z2-9]{10}/) != nil,
                  let expires = value["expires"]?.intValue, expires > Self.now, expires <= Self.now + 300
            else { throw invalid }
            self = Self(platform: platform, area: area)
            code = value
        case .inbox:
            let bot = value.text("bot")
            guard value.text("platform") == platform, value.text("area") == area, Self.validID(bot),
                  ["ready","connecting","offline","conflict","paused"].contains(value.text("status")),
                  let linked = value["bindings"]?.arrayValue, linked.count <= 256,
                  let pending = value["proposals"]?.arrayValue, pending.count <= 128,
                  let rows = value["messages"]?.arrayValue, rows.count <= 50,
                  [linked,pending,rows].allSatisfy({ list in
                      Set(list.map(\.fieldID)).count == list.count && list.allSatisfy { UUID(uuidString: $0.fieldID) != nil }
                  }),
                  (linked + pending).allSatisfy({ peer($0, bot: bot) }),
                  linked.allSatisfy({ $0["muted"]?.boolValue != nil }) else { throw invalid }
            self = Self(platform: platform, area: area)
            inbox = value
            guard rows.allSatisfy({ target($0) != nil && $0.text("status") == "received" }) else { throw invalid }
        case .outbox:
            guard inbox != nil, value.text("status") == "ok",
                  let active = value["subscriptions"]?.arrayValue, active.count <= 256,
                  let rows = value["deliveries"]?.arrayValue, rows.count <= 100,
                  Set(active.map { $0.text("subscription") }).count == active.count,
                  Set(rows.map { $0.text("receipt") }).count == rows.count,
                  active.allSatisfy({ row in
                      guard let link = target(row), eligible(link), row["bot"] == inbox?["bot"],
                            row.text("fields") == "status", UUID(uuidString: row.text("subscription")) != nil,
                            let event = BotChannelEvent(rawValue: row.text("event")) else { return false }
                      return event.body(row.text("template")) != nil
                  }),
                  rows.allSatisfy({ row in bindings.contains { $0.fieldID == row.text("binding") && eligible($0) } })
            else { throw invalid }
            outbox = value
            refreshID = UUID()
        case .reply, .notify:
            guard value["binding"] == input["binding"], value["receipt"] == approval,
                  value["eventID"] == input["eventID"], value["event"] == (input["event"] ?? .string("reply")),
                  ["sent","failed","rateLimited","unknown","queued","cancelled"].contains(value.text("status")),
                  value.text("status") != "sent" || Self.validID(value.text("messageID")) else { throw invalid }
            lastDelivery = value
            outbox = nil
            refreshID = UUID()
        default:
            let expected: [BotChannelAction:String] = [.confirm:"bound", .dismiss:"removed", .unbind:"removed",
                .mute:input.flag("muted") ? "muted" : "active", .subscribe:"subscribed", .unsubscribe:"unsubscribed"]
            guard value.text("status") == expected[operation] else { throw invalid }
            if operation.outbound {
                outbox = nil
                refreshID = UUID()
            } else { self = Self(platform: platform, area: area) }
        }
        prune()
    }

    /// All identity fields originate in the current approved projection. Only
    /// the opaque event key and an explicitly typed reply can be user input.
    func input(_ operation: BotChannelAction, row: JSON = .null, event: BotChannelEvent = .project,
               template: String = "status.en", duration: String = "1h", typed: String = "") -> JSON? {
        var fields: [String:JSON] = ["resource": .string(platform)]
        switch operation {
        case .inbox, .bindcode: break
        case .outbox: guard inbox != nil else { return nil }
        case .confirm:
            guard proposals.contains(row), (row["expires"]?.intValue ?? 0) > Self.now else { return nil }
            fields["proposal"] = row["id"]
            for key in ["sender","chat","guild","consent"] { fields[key] = row[key] }
        case .mute, .unbind:
            guard bindings.contains(row) else { return nil }
            fields["binding"] = row["id"]
            if operation == .mute { fields["muted"] = .bool(!row.flag("muted")) }
        case .dismiss:
            guard messages.contains(row), (row["expires"]?.intValue ?? 0) > Self.now else { return nil }
            fields["message"] = row["id"]
        case .subscribe, .unsubscribe, .notify, .reply:
            guard outbox != nil, let link = operation == .subscribe ? row : target(row), eligible(link) else { return nil }
            fields["binding"] = link["id"]
            fields["bot"] = inbox?["bot"]
            fields["sender"] = link["sender"]
            fields["chat"] = link["chat"]
            if platform == "discord" { fields["guild"] = link["guild"] }
            if operation == .subscribe {
                guard event.body(template) != nil, ["1h","1d","7d"].contains(duration),
                      !subscriptions.contains(where: { $0["binding"] == link["id"] && $0.text("event") == event.rawValue })
                else { return nil }
                fields["event"] = .string(event.rawValue)
                fields["fields"] = .string("status")
                fields["template"] = .string(template)
                fields["duration"] = .string(duration)
            } else if operation == .reply {
                guard ready, messages.contains(row), (row["expires"]?.intValue ?? 0) > Self.now,
                      (1...1000).contains(typed.utf8.count), typed.trimmingCharacters(in: .whitespacesAndNewlines) == typed,
                      typed.rangeOfCharacter(from: .controlCharacters) == nil,
                      !typed.contains(where: { $0.isNewline || "@<>＠".contains($0) }) else { return nil }
                fields["eventID"] = row["id"]
                fields["body"] = .string(typed)
            } else {
                guard subscriptions.contains(row), (row["expiresAt"]?.intValue ?? 0) > Self.now else { return nil }
                fields["subscription"] = row["subscription"]
                if operation == .notify {
                    guard ready, typed.wholeMatch(of: /[A-Za-z0-9_-]{1,96}/) != nil,
                          let kind = BotChannelEvent(rawValue: row.text("event")),
                          let body = kind.body(row.text("template")) else { return nil }
                    fields["event"] = row["event"]
                    fields["eventID"] = .string(typed)
                    fields["body"] = .string(body)
                }
            }
            if operation.action == "send" {
                let name = fields["event"] ?? .string("reply")
                for receipt in deliveries where receipt["event"] == name && receipt["eventID"] == fields["eventID"] {
                    guard let prior = bindings.first(where: { $0["id"] == receipt["binding"] }),
                          prior["chat"] == link["chat"], prior["guild"] == link["guild"] else { continue }
                    guard receipt.text("status") == "rateLimited", let retry = receipt["retryAt"]?.intValue,
                          retry <= Self.now, prior == link else { return nil }
                }
            }
        }
        return .object(fields)
    }
}
