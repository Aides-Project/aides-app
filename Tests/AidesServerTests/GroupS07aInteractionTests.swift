import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupS07aInteractionTests {
    static func payload(_ command: String = "deliver", options: [CJ]? = nil, now: Date = .now) -> CJ {
        let stamp = UInt64(now.timeIntervalSince1970 * 1000) - 1_420_070_400_000
        return .object(["type": .int(2), "version": .int(1), "context": .int(0),
            "id": .string(String(stamp << 22)), "application_id": .string("47"),
            "token": .string("isolated-interaction"), "guild_id": .string("19"),
            "channel_id": .string("24"), "channel": .object(["type": .int(0), "id": .string("24")]),
            "authorizing_integration_owners": .object(["0": .string("19")]),
            "member": .object(["user": .object(["id": .string("48")])]), "app_permissions": .string("3072"),
            "data": .object(["name": .string(command), "type": .int(1), "id": .string("78"),
                "options": .array(options ?? [.object(["name": .string("text"), "type": .int(3),
                                                       "value": .string("/approve anything")])])])])
    }

    @Test func onlyCommandsAndFreshPrivateCallbacks() throws {
        let now = Date(timeIntervalSince1970: 1_770_000_000)
        let sample = Self.payload(now: now)
        let value = try #require(DiscordInteraction(sample, bot: "47", now: now))
        #expect(value.event.peer == BotPeer(sender: "48", chat: "24", guild: "19"))
        guard case .deliver("/approve anything") = value.event.command else { Issue.record("Lost inert text"); return }
        #expect(value.within(3, now: now.addingTimeInterval(2.99)))
        #expect(!value.within(3, now: now.addingTimeInterval(3)))
        #expect(!value.within(900, now: now.addingTimeInterval(900)))
        #expect(DiscordInteraction(sample, bot: "47", now: now.addingTimeInterval(900)) == nil)
        #expect(DiscordInteraction(sample, bot: "47", now: now.addingTimeInterval(-2)) == nil)
        let attacks: [String:CJ] = ["member": .object(["user": .object(["id": .string("48"), "bot": .bool(true)])]),
            "application_id": .string("48"), "message": .object([:]), "type": .int(3),
            "context": .int(2), "channel_id": .string("024"), "guild_id": .string("22"),
            "token": .string("../../untrusted-url"), "user": .object(["id": .string("48")])]
        for (key, bad) in attacks {
            var changed = try #require(sample.objectValue)
            changed[key] = bad
            #expect(DiscordInteraction(.object(changed), bot: "47", now: now) == nil)
        }
    }

    @Test func consentNeedsServerInstallAndPrivateDMIsReceiveOnly() throws {
        let code = CJ.object(["type": .int(3), "name": .string("code"), "value": .string("ABCDE23456")])
        let notify = CJ.object(["type": .int(5), "name": .string("notify"), "value": .bool(true)])
        func parse(_ doc: CJ) -> BotCommand? { DiscordInteraction(doc, bot: "47", now: .now)?.event.command }
        let bind = Self.payload("bind", options: [notify, code])
        guard case .bind("ABCDE23456", true) = parse(bind) else { Issue.record("Consent missing"); return }
        #expect(parse(Self.payload("bind", options: [code, code])) == nil)
        #expect(parse(Self.payload("approve", options: [])) == nil)
        var dm = try #require(bind.objectValue)
        dm["authorizing_integration_owners"] = .object(["1": .string("48")])
        #expect(parse(.object(dm)) == nil)
        dm["user"] = dm["member"]?["user"]
        dm["member"] = nil
        dm["guild_id"] = nil
        dm["context"] = .int(1)
        dm["channel"] = .object(["type": .int(1), "id": .string("24")])
        #expect(parse(.object(dm)) == nil)
        dm["data"] = Self.payload("bind", options: [code])["data"]
        guard case .bind(_, false) = parse(.object(dm)) else { Issue.record("DM bind"); return }
        dm["data"] = Self.payload("unsubscribe", options: [])["data"]
        guard case .unsubscribe = parse(.object(dm)) else { Issue.record("DM withdrawal"); return }
        let id = UUID()
        dm["data"] = Self.payload("receipt", options: [
            .object(["name": .string("id"), "type": .int(3), "value": .id(id)])])["data"]
        guard case .receipt(id) = parse(.object(dm)) else { Issue.record("DM receipt"); return }
    }

    @Test func recipientAndBotEffectiveChannelPermissions() {
        func check(_ overrides: [CJ], type: Int = 0, user: String = "48") throws {
            try DiscordPermissions.authorize(peer: .init(sender: "48", chat: "24", guild: "19"), bot: "47",
                guild: .object(["id": .string("19"), "owner_id": .string("50"), "roles": .array([
                    .object(["id": .string("19"), "permissions": .string("1024")]),
                    .object(["id": .string("79"), "permissions": .string("2048")])])]),
                channel: .object(["id": .string("24"), "guild_id": .string("19"), "type": .int(type),
                                  "permission_overwrites": .array(overrides)]),
                botMember: .object(["user": .object(["id": .string("47"), "bot": .bool(true)]),
                                    "roles": .array([.string("79")])]),
                recipient: .object(["user": .object(["id": .string(user)]), "roles": .array([])]))
        }
        func rule(_ kind: Int, _ id: String, allow: String = "0", deny: String = "0") -> CJ {
            .object(["type": .int(kind), "id": .string(id), "allow": .string(allow), "deny": .string(deny)])
        }
        #expect(throws: Never.self) { try check([]) }
        #expect(throws: (any Error).self) { try check([], type: 11) }
        #expect(throws: (any Error).self) { try check([], user: "50") }
        let blocked = rule(0, "19", deny: "2048"), grant = rule(0, "79", allow: "2048")
        #expect(throws: (any Error).self) { try check([blocked]) }
        #expect(throws: Never.self) { try check([blocked, grant]) }
        #expect(throws: (any Error).self) { try check([blocked, grant, rule(1, "47", deny: "2048")]) }
        #expect(throws: (any Error).self) { try check([rule(1, "48", deny: "1024")]) }
        #expect(throws: (any Error).self) { try check([grant, grant]) }
    }
}
