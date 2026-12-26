import Foundation
import Testing
@testable import AidesServer

struct GroupH04outTests {
    private let now = Date(timeIntervalSince1970:1_800_000_000)
    private let workspace = UUID()

    private func binding(platform: String = "telegram", muted: Bool = false,
                         consent: Bool = true, guild: String? = nil) -> BotBinding {
        let scope = BotScope(workspace:workspace, area:UUID(), installation:UUID(), connection:UUID(),
                             generation:UUID(), platform:platform, bot:"100")
        return BotBinding(id:UUID(), scope:scope, peer:BotPeer(sender:"2", chat:"2", guild:guild),
                          since:now, muted:muted, consent:consent)
    }

    private func subscribe(_ box: inout BotOutbox, _ person: BotBinding) throws -> UUID {
        try box.subscribe(person, approval:UUID(), event:.taskCompleted, fields:"status",
                          template:"status.en", duration:"1h", now:now).id
    }

    private func notification(_ box: BotOutbox, _ person: BotBinding, _ id: UUID,
                              body: String = "Task completed.", key: String = "Task-12") throws -> BotOutbox.Intent {
        try box.intent(person, approval:UUID(), subscription:id, event:"task.completed",
                       eventID:key, body:body, message:nil, now:now)
    }

    @Test func immutableScopeConsentAndFixedVocabulary() throws {
        var box = BotOutbox()
        for person in [binding(muted:true), binding(consent:false), binding(platform:"discord"),
                       binding(guild:"9"), binding(platform:"other")] {
            #expect(throws:ComponentAdapterError.denied) { try subscribe(&box,person) }
        }
        let person = binding(), rule = try subscribe(&box,person)
        #expect(throws:ComponentAdapterError.conflict) { try subscribe(&box,person) }
        #expect(throws:ComponentAdapterError.denied) { try notification(box,binding(),rule) }
        #expect(throws:ComponentAdapterError.denied) { try notification(box,person,rule,body:"Task completed. Extra") }
        #expect(throws:ComponentAdapterError.denied) { try notification(box,person,rule,key:"@everyone") }
        #expect(throws:ComponentAdapterError.denied) {
            try box.subscribe(person, approval:UUID(), event:.taskFailed, fields:"name",
                              template:"status.en", duration:"1d", now:now)
        }
        #expect(throws:ComponentAdapterError.denied) {
            try box.subscribe(person, approval:UUID(), event:.taskFailed, fields:"status",
                              template:"status.en", duration:"unlimited", now:now)
        }
        #expect(throws:ComponentAdapterError.invalid) { try BotNotice.taskFailed.text(template:"custom") }
        #expect(try BotNotice.projectCompleted.text(template:"status.zh") == "项目已完成。")
        #expect(throws:ComponentAdapterError.denied) {
            try box.intent(person, approval:UUID(), subscription:rule, event:"task.completed",
                           eventID:"a", body:"Task completed.", message:nil, now:now.addingTimeInterval(3600))
        }
    }

    @Test(arguments:["telegram", "discord"])
    func crashAfterWriteLosesAcknowledgementButCannotReplay(platform: String) throws {
        var box = BotOutbox()
        let guild: String? = platform == "discord" ? "3" : nil
        let person = binding(platform:platform, guild:guild)
        let rule = try subscribe(&box,person)
        let first = try notification(box,person,rule), otherDevice = try notification(box,person,rule)
        try box.enqueue(first, now:now)
        #expect(throws:ComponentAdapterError.conflict) { try box.enqueue(otherDevice, now:now) }
        #expect(throws:ComponentAdapterError.conflict) { try box.claim(otherDevice, now:now) }
        try box.claim(first, now:now)
        let data = try JSONEncoder().encode(box)
        #expect(!String(decoding:data,as:UTF8.self).contains("Task completed."))
        box = try JSONDecoder().decode(BotOutbox.self,from:data)
        #expect(box.deliveries[first.key]?.status == .unknown)
        #expect(throws:ComponentAdapterError.conflict) { try box.claim(first, now:now) }
        #expect(throws:ComponentAdapterError.conflict) { try box.enqueue(otherDevice, now:now) }
        let newTarget = binding(platform:platform, guild:guild)
        box.prune(bindings:[newTarget.id:newTarget], now:now)
        #expect(box.deliveries.isEmpty && box.subscriptions.isEmpty)
        let redacted = String(decoding:try JSONEncoder().encode(box),as:UTF8.self)
        #expect(!redacted.contains("Task-12") && !redacted.contains(person.id.uuidString))
        let newRule = try subscribe(&box,newTarget)
        let rebound = try notification(box,newTarget,newRule)
        #expect(throws:ComponentAdapterError.conflict) { try box.enqueue(rebound,now:now) }
        let fresh = try notification(box,newTarget,newRule,key:"Task-13")
        try box.enqueue(fresh,now:now)
        try box.claim(fresh,now:now)
        let sent = try box.finish(fresh,result:.accepted(messageID:"456"),now:now)
        #expect(sent.status == .sent && sent.messageID == "456")
        #expect(throws:ComponentAdapterError.conflict) { try box.enqueue(fresh,now:now) }
    }

    @Test func revokeAndMuteCancelQueuedMessages() throws {
        var box = BotOutbox()
        let person = binding(), rule = try subscribe(&box,person)
        let plan = try notification(box,person,rule)
        try box.enqueue(plan,now:now)
        var muted = box
        let changed = BotBinding(id:person.id,scope:person.scope,peer:person.peer,since:now,muted:true,consent:true)
        muted.prune(bindings:[changed.id:changed],now:now)
        #expect(muted.deliveries.isEmpty && muted.subscriptions.isEmpty)
        #expect(throws:ComponentAdapterError.conflict) { try muted.claim(plan,now:now) }
        #expect(throws:ComponentAdapterError.conflict) { try box.claim(plan,now:now.addingTimeInterval(300)) }
        try box.unsubscribe(rule,target:person)
        #expect(box.deliveries[plan.key]?.status == .cancelled)
        #expect(throws:ComponentAdapterError.conflict) { try box.claim(plan,now:now) }
        box.prune(bindings:[person.id:person],now:now.addingTimeInterval(86400))
        #expect(box.deliveries.isEmpty)
    }

    @Test func providerThrottleOnlyAllowsNewApprovalAfterBackoff() throws {
        var box = BotOutbox()
        let person = binding(), rule = try subscribe(&box,person)
        let one = try notification(box,person,rule), two = try notification(box,person,rule)
        try box.enqueue(one,now:now)
        try box.claim(one,now:now)
        let result = try box.finish(one,result:.rateLimited(seconds:60),now:now)
        let later = now.addingTimeInterval(60)
        #expect(result.status == .rateLimited && result.retryAt == later)
        #expect(throws:ComponentAdapterError.conflict) { try box.enqueue(two,now:now) }
        #expect(throws:ComponentAdapterError.conflict) { try box.enqueue(one,now:later) }
        try box.enqueue(two,now:later)
        try box.claim(two,now:later)
        #expect(try box.finish(two,result:.accepted(messageID:"invalid"),now:later).status == .unknown)
        #expect(throws:ComponentAdapterError.conflict) { try box.enqueue(one,now:later) }
    }

    @Test func replyMustReferenceLiveLocalReceiptAndNeverPersistsText() throws {
        var box = BotOutbox()
        let person = binding()
        let row = BotMessage(id:UUID(), binding:person.id, event:"101", received:now,
                             expires:now.addingTimeInterval(60), text:"Untrusted inbox body")
        func reply(_ body: String, to target: BotBinding, at time: Date) throws -> BotOutbox.Intent {
            try box.intent(target,approval:UUID(),subscription:nil,event:"reply",
                           eventID:row.id.uuidString,body:body,message:row,now:time)
        }
        for raw in ["", "@here", "<#123>", "a\nb", String(repeating:"a",count:1001)] {
            #expect(throws:ComponentAdapterError.denied) { try reply(raw,to:person,at:now) }
        }
        #expect(throws:ComponentAdapterError.denied) { try reply("ok",to:binding(),at:now) }
        #expect(throws:ComponentAdapterError.denied) { try reply("ok",to:person,at:row.expires) }
        let plan = try reply("A self-authored reply",to:person,at:now)
        try box.enqueue(plan,now:now)
        let data = String(decoding:try JSONEncoder().encode(box),as:UTF8.self)
        #expect(!data.contains(row.text) && !data.contains(plan.body))
        let unclaimed = try box.finish(plan,result:.accepted(messageID:"1"),now:now)
        #expect(unclaimed.status == .failed && unclaimed.messageID == nil)
    }
}
