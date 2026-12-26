import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupS07bRouteTests {
    @Test func hostOwnsEveryRouteAndSeparatesSendPermission() {
        let operations = Set(["bindcode","confirm","inbox","mute","unbind","dismiss",
                              "outbox","subscribe","unsubscribe","notify","reply","status"])
        let routes = GroupS07b.routes
        #expect(routes.count == operations.count)
        #expect(Set(routes.map(\.operation)) == operations)
        for route in routes {
            guard case .specialized = route.endpoint else { Issue.record("Generic endpoint"); continue }
            #expect(route.profile == "telegram")
            #expect(route.origin == "https://api.telegram.org")
            let widget = route.operation == "status"
            #expect(route.callers == (widget ? ["widget"] : ["view"]))
            #expect(route.uses == [.display])
            #expect(route.methods == ["token"])
            #expect(route.inputs.contains("resource"))
            #expect(route.inputs.isDisjoint(with:["url","token","method","authorization","headers"]))
            let receiveOnly = widget || BotChannel.operations.contains(route.operation)
            #expect(route.scopes == (receiveOnly ? ["bot.receive"] : ["bot.receive","bot.send"]))
        }
    }

    @Test func oldQueueNeverCrossesIntoNewArea() throws {
        var ledger = BotLedger()
        let first = BotScope(workspace:UUID(),area:UUID(),installation:UUID(),connection:UUID(),
                             generation:UUID(),platform:"telegram",bot:"47")
        let second = BotScope(workspace:first.workspace,area:UUID(),installation:first.installation,
                              connection:first.connection,generation:first.generation,platform:"telegram",bot:"47")
        let time = Date(timeIntervalSince1970:1_800_000_000)
        let peer = BotPeer(sender:"52",chat:"52",guild:nil)
        func bind(_ scope: BotScope, at date: Date, eventID: String) throws -> UUID {
            let (code,_) = try ledger.issue(scope,now:date)
            let bind = BotEvent(id:eventID,peer:peer,sentAt:date,command:.bind(code:code,notify:true))
            _ = try ledger.accept(bind,key:scope.key,now:date)
            let proposal = try #require(ledger.proposals.values.first)
            return try ledger.confirm(proposal.id,scope:scope,peer:peer,consent:true,now:date)
        }
        let old = try bind(first,at:time.addingTimeInterval(-5),eventID:"100")
        let event = BotEvent(id:"101",peer:peer,sentAt:time.addingTimeInterval(-2),command:.deliver("first"))
        let receipt = try ledger.accept(event,key:first.key,now:time)
        let new = try bind(second,at:time,eventID:"102")
        #expect(ledger.bindings[old] == nil)
        #expect(!ledger.canAcknowledge(event,receipt:receipt,key:first.key,now:time))
        #expect(try ledger.accept(event,key:second.key,now:time).status == "duplicate")
        let late = BotEvent(id:"103",peer:peer,sentAt:time,command:.deliver("uncertain"))
        #expect(try ledger.accept(late,key:second.key,now:time).status == "rejected")
        #expect(ledger.messages.isEmpty)
        let later = time.addingTimeInterval(1)
        let fresh = BotEvent(id:"104",peer:peer,sentAt:later,command:.deliver("second"))
        #expect(try ledger.accept(fresh,key:second.key,now:later).status == "received")
        #expect(ledger.messages.count == 1)
        #expect(ledger.messages.values.first?.binding == new)
    }
}
