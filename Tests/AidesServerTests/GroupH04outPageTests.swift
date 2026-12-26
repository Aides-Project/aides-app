import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupH04outPageTests {
    let now = Date(timeIntervalSince1970:1_800_000_000)

    @Test func onlyCurrentPairedViewReceiptAuthorizesWrites() throws {
        let origin = UUID(), reviewer = UUID(), binding = UUID(), area = UUID(), generation = UUID()
        let valid: [String:CJ] = [
            "source":.string("view"), "serviceView":.bool(true), "pageGrant":.string("live"),
            "status":.string("dispatching"), "operation":.string("notify"), "device":.id(origin),
            "binding":.id(binding), "generation":.id(generation), "version":.int(1), "area":.id(area),
            "approver":.id(reviewer), "decisionTime":.int(Int(now.timeIntervalSince1970 * 1000))
        ]
        func verify(_ row: [String:CJ], at time: Date) throws -> UUID {
            try BotOutboxPage.reviewer(.object(row),operation:"notify",origin:origin,area:area,
                binding:binding,generation:generation,version:1,now:time)
        }
        #expect(try verify(valid,at:now) == reviewer)
        for offset in [-1.0, 300.0] {
            #expect(throws:ComponentAdapterError.denied) { try verify(valid,at:now.addingTimeInterval(offset)) }
        }
        for key in valid.keys {
            var changed = valid
            changed[key] = nil
            #expect(throws:ComponentAdapterError.denied) { try verify(changed,at:now) }
        }
        let invalidFields: [String:CJ] = [
            "source":.string("agent"), "chatGesture":.bool(true), "serviceView":.bool(false),
            "status":.string("waiting"), "operation":.string("reply"), "binding":.id(UUID()),
            "device":.id(UUID()), "area":.id(UUID()), "generation":.id(UUID()), "version":.int(2)
        ]
        for (field,value) in invalidFields {
            var changed = valid
            changed[field] = value
            #expect(throws:ComponentAdapterError.denied) { try verify(changed,at:now) }
        }
    }

    @Test(arguments:["telegram","discord"])
    func withdrawalDuringPostPreparationAndRedactedProjection(platform: String) throws {
        let scope = BotScope(workspace:UUID(),area:UUID(),installation:UUID(),connection:UUID(),
                             generation:UUID(),platform:platform,bot:"777")
        let peer = BotPeer(sender:"111",chat:"111",guild:platform == "discord" ? "222" : nil)
        var ledger = BotLedger()
        let code = try ledger.issue(scope,now:now).0
        let bind = BotEvent(id:"1",peer:peer,sentAt:now,command:.bind(code:code,notify:true))
        #expect(try ledger.accept(bind,key:scope.key,now:now).status == "pending")
        let proposal = try #require(ledger.proposals.keys.first)
        let id = try ledger.confirm(proposal,scope:scope,peer:peer,consent:true,now:now)
        ledger.streams[scope.key] = BotStream(key:scope.key,connection:scope.connection,
            generation:scope.generation,status:"ready",updated:now)
        let rule = UUID()
        let target: [String:CJ] = [
            "resource":.string(platform), "binding":.id(id), "bot":.string(scope.bot),
            "sender":.string(peer.sender), "chat":.string(peer.chat), "guild":.string(peer.guild ?? "")
        ]
        let fields = target.merging(["event":.string("project.completed"), "fields":.string("status"),
            "template":.string("status.zh"), "duration":.string("1d")]) { $1 }
        let subscription = BotOutboxPage(operation:"subscribe",input:.object(fields),approval:rule)
        #expect(try subscription.update(&ledger,scope:scope,now:now)["subscription"] == .id(rule))
        let approved = target.merging(["subscription":.id(rule), "event":.string("project.completed"),
            "eventID":.string("example"), "body":.string("项目已完成。")]) { $1 }
        for field in approved.keys {
            var changed = approved
            changed[field] = .string("different")
            let page = BotOutboxPage(operation:"notify",input:.object(changed),approval:UUID())
            if field == "eventID" { continue }
            #expect(throws:(any Error).self) { try page.prepare(ledger,scope:scope,now:now) }
        }
        let page = BotOutboxPage(operation:"notify",input:.object(approved),approval:UUID())
        ledger.streams[scope.key]?.status = "conflict"
        #expect(throws:ComponentAdapterError.unavailable) { try page.prepare(ledger,scope:scope,now:now) }
        ledger.streams[scope.key]?.status = "ready"
        let (destination,plan) = try page.prepare(ledger,scope:scope,now:now)
        #expect(destination == peer)
        try ledger.outbox.enqueue(plan,now:now)
        let projection = BotOutboxPage.projection(ledger,scope:scope,now:now)
        #expect(projection["subscriptions"]?.list.count == 1)
        #expect(projection["deliveries"]?.list.first?["status"] == .string("queued"))
        #expect(!String(decoding:try JSONEncoder().encode(projection),as:UTF8.self).contains("项目已完成"))
        let later = now.addingTimeInterval(1)
        let stop = BotEvent(id:"2",peer:peer,sentAt:later,command:.unsubscribe)
        #expect(try ledger.accept(stop,key:scope.key,now:later).status == "unsubscribed")
        #expect(throws:ComponentAdapterError.denied) { try page.prepare(ledger,scope:scope,now:later) }
        #expect(throws:ComponentAdapterError.conflict) { try ledger.outbox.claim(plan,now:later) }
        let revoked = BotOutboxPage.projection(ledger,scope:scope,now:later)
        #expect(revoked["subscriptions"] == .array([]) && revoked["deliveries"] == .array([]))
    }
}
