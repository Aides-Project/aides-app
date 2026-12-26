import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension EcoE01bTests {
    static let check = OutlookCalendarPeer.Step("GET","me/calendars/cal1",calendar)
    static let route = "me/calendars/cal1/events/occ-2"
    static let eventCheck = OutlookCalendarPeer.Step("GET",route,event())
    static let after: [String:CJ] = ["changeKey":.string("v2"),
        "start":.object(["dateTime":.string("2027-03-14T10:15:00"),"timeZone":.string("UTC")]),
        "end":.object(["dateTime":.string("2027-03-14T11:15:00"),"timeZone":.string("UTC")])]
    static func draft(_ extra: [String:CJ] = [:]) throws -> CJ {
        let original = try Self.parsed()
        let fields: [String:CJ] = [
            "resource":.string("cal1"),"id":.string("occ-2"),"version":original.row["version"] ?? .null,
            "title":.string("Review"),"guests":.int(1),"scope":.string("single"),
            "previousStart":.string("2027-03-14T09:15:00Z"),"previousEnd":.string("2027-03-14T10:15:00Z"),
            "start":.string("2027-03-14T10:15:00Z"),"end":.string("2027-03-14T11:15:00Z")
        ]
        return .object(fields.merging(extra) { _, value in value })
    }

    @Test func scopesAndCallersAreClosed() {
        #expect(EcoE01b.routes.count == 11)
        for route in EcoE01b.routes {
            #expect(route.methods == ["oauth"])
            #expect(route.requiresResource == (route.operation != "calendars"))
            #expect(route.callers.contains("widget") == (route.operation == "events"))
            #expect(!route.callers.contains("agent"))
            if route.action == "refresh" {
                #expect(route.callers == ["automation"])
                #expect(route.uses == [.storage,.display,.automation])
            } else { #expect(route.uses == [.display]) }
            if ["create","delete","update"].contains(route.action) {
                #expect(route.callers == ["view"])
                #expect(route.scopes == ["read","write"])
            } else { #expect(route.scopes == ["read"]) }
        }
    }

    @Test func guardedLinkNeverFollowsProviderRedirectsOrCrossTenantTargets() throws {
        let base = "https://outlook.live.com"
        let user = "9188040d-6c67-4c5b-b112-36a304b66dad:user"
        let raw = base + "/owa/?itemid=a%3D&exvsurl=1&path=/calendar/item"
        #expect(try EcoE01b.link(id:"a=",raw:raw,subject:user)["link"] == .string(base + "/calendar/item/a%3D"))
        #expect(throws:ComponentAdapterError.denied) { try EcoE01b.link(id:"a=",raw:raw,subject:"tenant:user") }
        #expect(throws:ComponentAdapterError.denied) { try EcoE01b.link(id:"a=",raw:raw + "&redirect=1",subject:user) }
        #expect(throws:ComponentAdapterError.denied) { try EcoE01b.link(id:"b=",raw:raw,subject:user) }
    }

    @Test func rescheduleUsesOnePatchAndReadback() async throws {
        let peer = OutlookCalendarPeer([Self.check,Self.eventCheck,.init("PATCH",Self.route,Self.event(Self.after)),
                                        .init("GET",Self.route,Self.event(Self.after))])
        let result = try await peer.api().change("move",Self.draft(),invocation:UUID())
        #expect(result["status"] == .string("verified"))
        let sent = await peer.sent
        #expect(sent.count == 1)
        #expect(sent.first?["start"]?["dateTime"] == .string("2027-03-14T10:15:00"))
        #expect(sent.first?.objectValue?.count == 2)
        #expect(await peer.steps.isEmpty)
    }

    @Test func scopeChangeConflictsAndReadOnlyStopBeforeWrite() async throws {
        for changes in [["changeKey":CJ.string("new")],["attendees":.array([])],["type":.string("seriesMaster")]] {
            let peer = OutlookCalendarPeer([Self.check,.init("GET",Self.route,Self.event(changes))])
            await #expect(throws:ComponentAdapterError.conflict) {
                try await peer.api().change("cancel",Self.draft(),invocation:UUID())
            }
            #expect(await peer.sent.isEmpty)
        }
        let api = OutlookCalendarPeer([]).api(write:false)
        await #expect(throws:ComponentAdapterError.denied) {
            try await api.change("move",Self.draft(),invocation:UUID())
        }
    }

    @Test func seriesRetainsOriginalZoneAndOnlyUpdatesFirstStartDate() throws {
        let event = try Self.parsed(["type":.string("seriesMaster")])
        let next = try OutlookInterval("2027-03-14T10:15:00Z","2027-03-14T11:15:00Z")
        let changed = try OutlookCalendarGraph.patch(event,new:next)
        #expect(changed["start"]?["timeZone"] == .string("Pacific Standard Time"))
        #expect(changed["start"]?["dateTime"] == .string("2027-03-14T03:15:00"))
        #expect(throws:ComponentAdapterError.invalid) {
            try OutlookCalendarGraph.patch(event,new:OutlookInterval("2027-03-15T10:15:00Z","2027-03-15T11:15:00Z"))
        }
    }

    @Test func confirmedCancellationRequiresMissingItemNotMissingCalendar() async throws {
        let missing: CJ = .object(["error":.object(["code":.string("ErrorItemNotFound")])])
        let peer = OutlookCalendarPeer([Self.check,Self.eventCheck,.init("DELETE",Self.route,.null,204),
                                        .init("GET",Self.route,missing,404)])
        let result = try await peer.api().change("cancel",Self.draft(),invocation:UUID())
        #expect(result["status"] == .string("cancelled"))
        #expect(await peer.steps.isEmpty)
    }

    @Test func replyingOnceRequiresAttendeeAndConfirmedResponse() async throws {
        let invitation: [String:CJ] = ["isOrganizer":.bool(false),
            "responseStatus":.object(["response":.string("notResponded")])]
        let accepted = invitation.merging(["changeKey":.string("v2"),
            "responseStatus":.object(["response":.string("accepted")])]) { _,v in v }
        let input = try Self.draft(["response":.string("accepted")])
        for updated in [false,true] {
            let peer = OutlookCalendarPeer([Self.check,.init("GET",Self.route,Self.event(invitation)),
                .init("POST",Self.route + "/accept",.null,202),.init("GET",Self.route,Self.event(updated ? accepted:invitation))])
            if updated {
                let result = try await peer.api().change("reply",input,invocation:UUID())
                #expect(result["status"] == .string("verified"))
            } else {
                await #expect(throws:ComponentAdapterError.unknown) {
                    try await peer.api().change("reply",input,invocation:UUID())
                }
            }
            #expect(await peer.sent == [.object(["sendResponse":.bool(true)])])
            #expect(await peer.steps.isEmpty)
        }
    }

    @Test func createContainsUniqueTransactionAndNoInvitees() async throws {
        let created = Self.event(Self.after.merging(["type":.string("singleInstance"),"attendees":.array([])]) { _,v in v })
        let peer = OutlookCalendarPeer([Self.check,.init("POST","me/calendars/cal1/events",created,201),
                                        .init("GET",Self.route,created)])
        let stamp = UUID()
        let result = try await peer.api().change("create",Self.draft(),invocation:stamp)
        #expect(result["status"] == .string("verified"))
        let body = await peer.sent.first
        #expect(body?["transactionId"] == .string(stamp.uuidString))
        #expect(body?["attendees"] == nil)
        #expect(await peer.steps.isEmpty)
    }
}

extension EcoE01bTests {
    @Test func pairedWritesExcludeSameCalendarAndThrottleOnlyOneSubject() async throws {
        let gate = OutlookCalendarGate()
        let result = try await gate.edit("tenant:alice",calendar:"A") {
            await #expect(throws:ComponentAdapterError.conflict) {
                try await gate.edit("tenant:alice",calendar:"A") { .null }
            }
            return try await gate.edit("tenant:bob",calendar:"A") { .string("separate") }
        }
        #expect(result == .string("separate"))
        let now = Date.now
        await gate.throttle("tenant:alice",seconds:60,now:now)
        await gate.throttle("tenant:alice",seconds:1,now:now)
        await #expect(throws:ComponentAdapterError.unavailable) {
            try await gate.check("tenant:alice",now:now.addingTimeInterval(10))
        }
        try await gate.check("tenant:bob",now:now)
        try await gate.check("tenant:alice",now:now.addingTimeInterval(61))
        _ = try await gate.edit("tenant:alice",calendar:"A") { .null }
    }

    @Test func transportAndAuthorizationErrorsDoNotTriggerNewWrites() async throws {
        for status in [401,403,429,500,503] {
            let peer = OutlookCalendarPeer([.init("GET","me/calendars/cal1",.null,status)])
            await #expect(throws:(any Error).self) {
                try await peer.api().change("cancel",Self.draft(),invocation:UUID())
            }
            #expect(await peer.sent.isEmpty)
            #expect(await peer.steps.isEmpty)
        }
        let input = try Self.draft()
        for failure in [ServiceTransportError.timeout,.connection] {
            let api = OutlookCalendarGraph(resource:"cal1",binding:"A",subject:"user1",write:true) { _,_,_,_ in throw failure }
            await #expect(throws:failure) { try await api.change("move",input,invocation:UUID()) }
        }
    }
}
