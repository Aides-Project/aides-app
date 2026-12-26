import AidesCore
import Foundation

/// Compute both identities' channel access without requesting a guild roster,
/// message history, privileged intents, or any persistent permission cache.
enum DiscordPermissions {
    static func authorize(peer: BotPeer, bot: String, guild: CJ, channel: CJ,
                          botMember: CJ, recipient: CJ) throws {
        let denied = ComponentAdapterError.denied
        guard let server = peer.guild, BotKey.validID(server), guild["id"] == .string(server),
              let owner = guild["owner_id"]?.stringValue, BotKey.validID(owner),
              let roles = guild["roles"]?.arrayValue, roles.count <= 512,
              channel["type"] == .int(0), channel["id"] == .string(peer.chat),
              channel["guild_id"] == .string(server),
              let overwrites = channel["permission_overwrites"]?.arrayValue, overwrites.count <= 1024
        else { throw denied }
        var permissions = [String:UInt64]()
        for role in roles {
            guard let id = role["id"]?.stringValue, BotKey.validID(id), permissions[id] == nil,
                  let bits = role["permissions"]?.stringValue.flatMap(UInt64.init) else { throw denied }
            permissions[id] = bits
        }
        guard let base = permissions[server] else { throw denied }

        struct Change {
            var allow: UInt64 = 0
            var deny: UInt64 = 0
            func apply(to bits: UInt64) -> UInt64 { (bits & ~deny) | allow }
        }
        var changes = [String:Change]()
        for rule in overwrites {
            guard let id = rule["id"]?.stringValue, BotKey.validID(id),
                  let kind = rule["type"]?.intValue, kind == 0 || kind == 1,
                  changes["\(kind):\(id)"] == nil,
                  let allow = rule["allow"]?.stringValue.flatMap(UInt64.init),
                  let denyBits = rule["deny"]?.stringValue.flatMap(UInt64.init),
                  allow & denyBits == 0 else { throw denied }
            changes["\(kind):\(id)"] = Change(allow: allow, deny: denyBits)
        }

        func effective(_ member: CJ, id: String, isBot: Bool) throws -> UInt64 {
            guard member["user"]?["id"] == .string(id),
                  (member["user"]?["bot"] ?? .bool(false)) == .bool(isBot),
                  (member["pending"] ?? .bool(false)) == .bool(false),
                  let assigned = member["roles"]?.arrayValue, assigned.count <= 512 else { throw denied }
            var bits = base
            var combined = Change()
            for item in assigned {
                guard let role = item.stringValue, role != server, let extra = permissions[role] else { throw denied }
                bits |= extra
                if let rule = changes["0:" + role] {
                    combined.deny |= rule.deny
                    combined.allow |= rule.allow
                }
            }
            // Discord grants owners/admins access before per-channel overwrites.
            if owner == id || bits & 8 != 0 { return .max }
            bits = changes["0:" + server]?.apply(to: bits) ?? bits
            bits = combined.apply(to: bits)
            return changes["1:" + id]?.apply(to: bits) ?? bits
        }
        guard try effective(botMember, id: bot, isBot: true) & 3072 == 3072,
              try effective(recipient, id: peer.sender, isBot: false) & 1024 != 0 else { throw denied }
    }
}
