import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct GroupH04uiTests {
    typealias JSON = ComponentJSON
    typealias Action = BotChannelAction

    @MainActor final class Fixture {
        let platform: String
        let area = UUID()
        let install = JSON.string(UUID().uuidString)
        let workspace = JSON.string(UUID().uuidString)
        let generation = JSON.string(UUID().uuidString)
        let linkID = JSON.string(UUID().uuidString)
        let messageID = JSON.string(UUID().uuidString)
        let proposalID = JSON.string(UUID().uuidString)
        let subID = JSON.string(UUID().uuidString)
        var status = "ready"
        var additionalPages = [JSON]()
        var scopes = ["bot.receive","bot.send"]
        var notify = true
        var muted = false
        var spoof = false
        var online = true
        var next: JSON = .null
        var log: [ComponentClient.Payload] = []
        init(_ name: String) { platform = name }
        let now = BotChannelData.now
        var template = "status.zh"
        var peer: JSON {
            .object(["sender":.string("21"), "chat":.string(platform == "discord" ? "78" : "21"),
                     "guild":.string(platform == "discord" ? "79" : "")])
        }
        var proposal: JSON {
            peer.updating("id", proposalID).updating("consent", .bool(notify)).updating("expires", .number(Double(now + 60)))
        }
        var link: JSON {
            peer.updating("id", linkID).updating("consent", .bool(notify)).updating("muted", .bool(muted))
                .updating("since", .number(Double(now - 600)))
        }
        var message: JSON {
            peer.updating("id", messageID).updating("binding", linkID).updating("text", .string("/approve $state.body"))
                .updating("status", .string("received")).updating("expires", .number(Double(now + 60)))
        }
        var inbox: JSON {
            .object(["platform":.string(platform), "bot":.string("80"), "status":.string(status),
                     "area":.string(area.uuidString), "gap":.bool(true), "messages":.array([message]),
                     "bindings":.array([link]), "proposals":.array([proposal])])
        }
        var subscription: JSON {
            peer.updating("guild", platform == "discord" ? peer["guild"] : nil).updating("binding",linkID)
                .updating("bot",.string("80")).updating("subscription",subID).updating("event",.string("project.completed"))
                .updating("fields",.string("status")).updating("template",.string(template))
                .updating("expiresAt",.number(Double(now + 3600)))
        }
        var outbox: JSON {
            .object(["status":.string("ok"),"subscriptions":.array([subscription]),"deliveries":.array([])])
        }
        func delivery(_ state: String) -> JSON {
            .object(["binding":linkID,"receipt":log.last?["approval"] ?? .string(UUID().uuidString),
                     "event":.string("project.completed"),"eventID":.string("event-123"),"status":.string(state),
                     "updatedAt":.number(Double(now)),"retryAt":.number(Double(now + 37))])
        }

        var binding: JSON {
            .object(["id":.string("view"),"area":.string(area.uuidString),"entry":.string(platform),"kind":.string("view"),
                     "version":.number(1),"enabled":.bool(true),"installation":install,"connector":.string("connector"),
                     "connectorVersion":.number(1)])
        }
        var catalog: JSON {
            let actions = Action.allCases
            let names = JSON.array(actions.map { .string($0.rawValue) })
            let purposes = JSON.object(Dictionary(uniqueKeysWithValues: actions.map { ($0.rawValue, JSON.array([.string("display")])) }))
            let operations = actions.map { action in
                JSON.object(["id":.string(action.rawValue),"effects":.array(action.effects.map(JSON.string)),
                    "connection":.string(platform),"availability":.array([.string("view")]),
                    "execution":.object(["adapter":.string("host"),"version":.number(1),"capability":.string("service"),
                        "action":.string(action.action),"profile":.object(["id":.string(platform)])])])
            }
            let definition = JSON.object(["purposeUses":purposes,"operations":.array(operations)])
            let package = JSON.object(["id":install,"generation":generation,"manifest":.object(["id":.string("bot-channels")]),
                "connectors":.object([platform:definition])])
            let grant = JSON.object(["id":.string("connector"),"kind":.string("connector"),"area":.string(area.uuidString),
                "installation":install,"entry":.string(platform),"enabled":.bool(true),"version":.number(1),
                "resources":.array([.string(platform)]),"operations":names,"connection":.string("account")])
            let account = JSON.object(["id":.string("account"),"entry":.string(platform),"installation":install,
                "declaration":.string(platform),"method":.string("token"),"serviceOperations":names,
                "scopes":.array(scopes.map(JSON.string))])
            return .object(["revision":.number(1),"workspaceID":workspace,"bindings":.array([binding,grant] + additionalPages),
                            "installations":.array([package]),"connections":.array([account])])
        }
        lazy var client = ComponentClient(area: area) { [unowned self] body in
            if body["action"] == .string("catalog") { return catalog }
            log.append(body)
            if body["action"] == .string("invoke") {
                let action = try #require(Action(rawValue: body["operation"]?.stringValue ?? ""))
                let input = try #require(body["input"])
                let args = spoof ? input.updating("chat", .string("88")) : input
                let arguments = String(decoding: try JSONEncoder().encode(args), as: UTF8.self)
                let detail = JSON.object(["operation":.string(action.rawValue),"effects":.array(action.effects.map(JSON.string)),
                    "target":.string("Host"),"arguments":.string(arguments)])
                let summary = [action.rawValue,action.effects.joined(separator: ", "),"Host","","",arguments].joined(separator: "\n")
                return .object(["status":.string("waiting"),"approval":body["requestID"]!,"review":detail,
                                "summary":.string(summary),"pickup":.bool(true)])
            }
            if body["allow"] == .bool(false) { return .object(["status":.string("denied")]) }
            if next == .null { return .object(["status":.string("unknown")]) }
            return .object(["status":.string("ok"),"data":next])
        }

        func open() async throws -> BotChannelSession {
            await client.refresh(force: true)
            let actions: [JSON] = Action.allCases.map { op in
                let keys: [String]
                switch op {
                case .notify: keys = ["binding","bot","sender","chat","eventID","event","body","subscription"]
                case .reply: keys = ["binding","bot","sender","chat","eventID","body"]
                default: keys = []
                }
                var fields: [String:JSON] = ["resource":.string(platform)]
                for key in keys { fields[key] = .string("$state." + key) }
                if platform == "discord" && !keys.isEmpty { fields["guild"] = .string("$state.guild") }
                return .object(["id":.string(op.rawValue),"operation":.string(op.rawValue),"input":.object(fields)])
            }
            let page = try ComponentPage(.object(["title":.string("Channels"),"actions":.array(actions),
                "layout":.array([.object(["type":.string("text")])])]))
            return try BotChannelSession(client: client, binding: binding, page: page, connected: { self.online })
        }

        func idle(_ session: BotChannelSession) async throws {
            for _ in 0..<200 where session.busy { try await Task.sleep(for: .milliseconds(5)) }
            try #require(!session.busy)
        }

        func read(_ session: BotChannelSession) async throws {
            session.request(.inbox)
            try await idle(session)
            next = inbox
            session.decide(try #require(session.pending), allow: true)
            try await idle(session)
            session.request(.outbox)
            try await idle(session)
            next = outbox
            await session.pickup(try #require(session.pending), interval: .milliseconds(1))
        }
    }

    @Test(arguments: ["discord","telegram"])
    func permissionsAndWireInputs(_ source: String) throws {
        let f = Fixture(source)
        var data = BotChannelData(platform: source, area: f.area.uuidString)
        try data.accept(f.inbox, for: .inbox, input: .null, approval: .null)
        let proposal = try #require(data.proposals.first)
        #expect(data.input(.confirm,row:proposal)?["proposal"] == f.proposalID)
        #expect(data.input(.confirm,row:proposal.updating("consent",.bool(false))) == nil)
        #expect(data.input(.mute,row:f.link)?["muted"] == .bool(true))
        #expect(data.input(.unbind,row:f.link)?["binding"] == f.linkID)
        let message = try #require(data.messages.first)
        #expect(data.input(.dismiss,row:message)?["message"] == f.messageID)
        try data.accept(f.outbox, for: .outbox, input: .null, approval: .null)
        let row = try #require(data.destinations(.project).first)
        #expect(data.input(.unsubscribe,row:row)?["subscription"] == f.subID)
        #expect(data.input(.notify,row:row.updating("chat",.string("99")),typed:"event-123") == nil)
        #expect(data.input(.subscribe,row:f.link) == nil)
        #expect(data.input(.subscribe,row:f.link,event:.task)?["fields"] == .string("status"))
        #expect(data.input(.subscribe,row:f.link,event:.failure,duration:"30d") == nil)
        let reply = try #require(data.input(.reply,row:message,typed:"Hello"))
        #expect(reply["body"] == .string("Hello") && reply["eventID"] == f.messageID)
        #expect(!reply.prettyJSON.contains("/approve"))
        for invalid in ["@all","<@321>","x\ny","  ",String(repeating:"字",count:334)] {
            #expect(data.input(.reply,row:message,typed:invalid) == nil)
        }
        data.prune(now: f.now + 61)
        #expect(data.proposals.isEmpty && data.messages.isEmpty)
        data.prune(now: f.now + 3601)
        #expect(data.subscriptions.isEmpty)
    }

    @Test(arguments: ["discord","telegram"])
    func genuineReviewAndRemotePickup(_ source: String) async throws {
        let f = Fixture(source)
        let session = try await f.open()
        #expect(f.log.isEmpty)
        f.client.componentPreferences = ["zh-Hans"]
        #expect(session.inboxTitle == "收件箱")
        f.client.componentPreferences = ["not a language tag"]
        #expect(session.inboxTitle == "Inbox")
        f.client.componentPreferences = ["en"]
        #expect(session.inboxTitle == "Inbox")
        #expect(f.log.isEmpty)
        try await f.read(session)
        let row = try #require(session.data.destinations(.project).first)
        #expect(session.data.destinations(.task).isEmpty)
        session.request(.notify,row:row,typed:"event-123")
        try await f.idle(session)
        let input = try #require(f.log.last?["input"])
        #expect(input["body"] == .string("项目已完成。") && input["guild"] == row["guild"])
        #expect(f.log.last?["readOnly"] == .bool(false))
        let review = try #require(session.pending)
        f.next = f.delivery("sent").updating("receipt",review["approval"]).updating("messageID",.string("1234"))
        session.decide(review,allow:true)
        session.decide(review,allow:true)
        try await f.idle(session)
        #expect(session.data.lastDelivery?["status"] == .string("sent"))
        #expect(f.log.filter { $0["approval"] == review["approval"] }.count == 1)
        #expect(f.log.filter { $0["pickup"] == .bool(true) }.count == 1)
        f.online = false
        session.tick()
        #expect(session.data.inbox == nil && session.data.lastDelivery == nil && !session.current)
    }

    @Test(arguments: ["discord","telegram"])
    func cancellationTamperAndRevocation(_ source: String) async throws {
        let f = Fixture(source)
        let session = try await f.open()
        try await f.read(session)
        let row = try #require(session.data.messages.first)
        session.request(.reply,row:row,typed:"Reply")
        try await f.idle(session)
        session.decide(try #require(session.pending),allow:false)
        try await f.idle(session)
        #expect(f.log.last?["allow"] == .bool(false))
        f.spoof = true
        session.request(.reply,row:row,typed:"Reply")
        try await f.idle(session)
        #expect(session.pending == nil && session.data.inbox == nil)
        f.spoof = false
        try await f.read(session)
        session.request(.reply,row:try #require(session.data.messages.first),typed:"Reply")
        try await f.idle(session)
        let pending = try #require(session.pending)
        let before = f.log.count
        f.scopes = ["bot.receive"]
        await f.client.refresh(force: true)
        session.decide(pending,allow:true)
        #expect(f.log.count == before && session.data.inbox == nil)
        let limited = try await f.open()
        #expect(limited.permits(.inbox) && !limited.permits(.outbox) && !limited.permits(.notify))
    }

    @Test(arguments: ["discord","telegram"])
    func pausedConsentLossAndRetry(_ source: String) throws {
        let f = Fixture(source)
        var data = BotChannelData(platform: source, area: f.area.uuidString)
        for status in ["conflict","offline","paused","connecting"] {
            f.status = status
            try data.accept(f.inbox, for: .inbox, input: .null, approval: .null)
            try data.accept(f.outbox, for: .outbox, input: .null, approval: .null)
            #expect(data.destinations(.project).isEmpty)
        }
        f.status = "ready"
        try data.accept(f.inbox, for: .inbox, input: .null, approval: .null)
        for status in ["sent","queued","unknown","failed","rateLimited"] {
            let results = f.outbox.updating("deliveries", .array([f.delivery(status)]))
            try data.accept(results, for: .outbox, input: .null, approval: .null)
            let subscription = try #require(data.subscriptions.first)
            #expect(data.input(.notify,row:subscription,typed:"event-123") == nil)
            #expect(data.input(.notify,row:subscription,typed:"other-ID")?["body"] == .string("项目已完成。"))
        }
        let expired = f.delivery("rateLimited").updating("retryAt",.number(Double(f.now - 1)))
        try data.accept(f.outbox.updating("deliveries",.array([expired])),for:.outbox,input:.null,approval:.null)
        #expect(data.input(.notify,row:data.subscriptions[0],typed:"event-123") != nil)
        f.muted = true
        try data.accept(f.inbox, for: .inbox, input: .null, approval: .null)
        #expect(!data.eligible(f.link))
        f.notify = false
        f.muted = false
        try data.accept(f.inbox, for: .inbox, input: .null, approval: .null)
        #expect(!data.eligible(f.link))
        #expect(throws: (any Error).self) { try data.accept(f.outbox, for: .outbox, input: .null, approval: .null) }
    }
    @Test(arguments: ["discord","telegram"])
    func expiredPendingReviewAndUnknownReply(_ source: String) async throws {
        let f = Fixture(source)
        let session = try await f.open()
        let impact = f.client.botReviewSource("Account", binding: f.binding, operation: "notify")
        #expect(impact.contains(f.area.uuidString))
        #expect(f.client.botReviewSource("Account", binding: f.binding, operation: "other") == "Account")
        try await f.read(session)
        let row = try #require(session.data.messages.first)
        session.request(.reply, row: row, typed: "Draft")
        try await f.idle(session)
        let pending = try #require(session.pending)
        let before = f.log.count
        session.tick(now: .now.addingTimeInterval(63))
        session.decide(pending, allow: true)
        #expect(f.log.count == before && session.data.messages.isEmpty && session.pending == nil)
        try await f.read(session)
        session.request(.reply, row: try #require(session.data.messages.first), typed: "New reply")
        try await f.idle(session)
        f.next = .null
        session.decide(try #require(session.pending), allow: true)
        try await f.idle(session)
        #expect(session.data.messages.isEmpty && session.notice != nil)
        let sent = f.log.count
        session.tick()
        #expect(f.log.count == sent)
    }

    @Test func challengeIsScopedAndDiscordPrivateChatIsInboundOnly() throws {
        let f = Fixture("discord")
        var data = BotChannelData(platform: f.platform, area: f.area.uuidString)
        let code = JSON.object(["area":.string(f.area.uuidString),"bot":.string("80"),
                                "expires":.number(Double(f.now + 299)),"code":.string("AB23CD45EF")])
        let other = code.updating("area",.string(UUID().uuidString))
        #expect(throws: (any Error).self) { try data.accept(other, for: .bindcode, input: .null, approval: .null) }
        try data.accept(code, for: .bindcode, input: .null, approval: .null)
        #expect(data.code != nil)
        data.prune(now: f.now + 301)
        #expect(data.code == nil)
        let link = f.link.updating("guild", .string(""))
        let inbox = f.inbox.updating("bindings", .array([link])).updating("messages", .array([]))
        try data.accept(inbox, for: .inbox, input: .null, approval: .null)
        #expect(!data.eligible(link))
        #expect(data.input(.subscribe, row: link) == nil)
    }
}
