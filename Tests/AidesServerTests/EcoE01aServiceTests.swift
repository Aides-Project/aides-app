import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor CalendarPeer {
    let stale: Bool
    var writes = 0
    init(stale:Bool = false) { self.stale = stale }
    static let resource = "team@example.test"
    static let event: CJ = .object(["id":.string("review_1"),"status":.string("confirmed"),
        "etag":.string("\"111\""),"summary":.string("Design"),"organizer":.object(["self":.bool(true)]),
        "start":.object(["date":.string("2027-01-01")]),"end":.object(["date":.string("2027-01-02")])])
    static func json(_ value:CJ,status:Int = 200) throws -> ServiceResponse {
        try ServiceResponse(status:status,headers:[:],body:JSONEncoder().encode(value))
    }
    func move(_ command: ServiceCommand,_ path:[String],_ query:[URLQueryItem],_ headers:[String:String]) throws -> ServiceResponse {
        #expect(path == ["calendars",Self.resource,"events","review_1"])
        var result = Self.event.objectValue ?? [:]
        switch command {
        case .get:
            if writes == 1 || stale { result["etag"] = .string("\"222\"") }
            if writes == 1 {
                result["start"] = .object(["date":.string("2027-02-01")])
                result["end"] = .object(["date":.string("2027-02-02")])
            }
        case let .patch(body):
            #expect(headers == ["If-Match":"\"111\""])
            #expect(query == [.init(name:"sendUpdates",value:"all")])
            #expect(body == .object(["start":.object(["date":.string("2027-02-01")]),
                                     "end":.object(["date":.string("2027-02-02")])]))
            writes += 1
        default: throw ComponentAdapterError.denied
        }
        return try Self.json(.object(result))
    }
}

struct EcoE01aServiceTests {
    @Test func separateProjectsAndBoundaries() throws {
        for route in EcoE01a.routes {
            if route.profile == "googlecalendaragent" {
                #expect(route.callers == ["agent"])
                #expect(route.action != "delete")
                #expect(route.uses == [.display,.localModel])
            } else { #expect(!route.callers.contains("agent")) }
        }
        for selector in ["primary","a/b@domain.test","team@example.test","../",""] {
            #expect(throws:ComponentAdapterError.denied) {
                try GoogleCalendarService(selector:selector,input:.object(["resource":.string("other@example.test")]),
                    agent:false,operation:"events",send:{ _,_,_,_ in fatalError() },tool:{ _,_ in fatalError() })
            }
        }
    }

    @Test(arguments: [false,true]) func moveAndVerifyOrReject(stale:Bool) async throws {
        let peer = CalendarPeer(stale:stale)
        let original = try GoogleCalendarEvent(CalendarPeer.event,resource:CalendarPeer.resource,agent:false)
        let proposal: CJ = .object(["id":.string(original.id),"version":.string(original.version),
            "scope":.string("single"),"guests":.int(0),"title":.string("Design"),"notify":.string("all"),
            "previousStart":.string("2027-01-01"),"previousEnd":.string("2027-01-02"),
            "start":.string("2027-02-01"),"end":.string("2027-02-02")])
        let api = try GoogleCalendarService(selector:CalendarPeer.resource,input:proposal,agent:false,operation:"move",
            send:{ try await peer.move($0,$1,$2,$3) },tool:{ _,_ in throw ComponentAdapterError.denied })
        if stale {
            await #expect(throws:ComponentAdapterError.conflict) { try await api.run() }
            #expect(await peer.writes == 0)
        } else {
            let result = try await api.run()
            #expect(result["status"] == .string("verified"))
            #expect(await peer.writes == 1)
        }
    }

    @Test func incrementalWindowAndExpiry() async throws {
        let api = try GoogleCalendarService(selector:CalendarPeer.resource,input:.object([:]),agent:false,
            operation:"refresh",send:{ _,path,query,_ in
                #expect(path == ["calendars",CalendarPeer.resource,"events"])
                #expect(!query.contains { ["timeMin","timeMax","orderBy"].contains($0.name) })
                let token = query.first { $0.name == "syncToken" }?.value
                if token == "expired" { return try CalendarPeer.json(.object([:]),status:410) }
                #expect(token == "base")
                if query.contains(.init(name:"pageToken",value:"more")) {
                    return try CalendarPeer.json(.object(["items":.array([.object(["id":.string("removed"),
                        "status":.string("cancelled")])]),"nextSyncToken":.string("new")]))
                }
                return try CalendarPeer.json(.object(["items":.array([CalendarPeer.event]),"nextPageToken":.string("more")]))
            },tool:{ _,_ in throw ComponentAdapterError.denied })
        guard case let .page(first,next,nil) = try await api.delta(.init(baseline:"base",next:nil)),
              next == "more", case .upsert("review_1",_) = first.first,
              case let .page(last,nil,watermark) = try await api.delta(.init(baseline:"base",next:next)),
              watermark == "new", case .delete("removed") = last.first,
              case .expired = try await api.delta(.init(baseline:"expired",next:nil))
        else { Issue.record("Google checkpoint advanced before the terminal page"); return }
    }

    @Test func agentReadProjectsOnlyBoundEvents() async throws {
        let api = try GoogleCalendarService(selector:CalendarPeer.resource,input:.object([
            "start":.string("2027-01-01"),"end":.string("2027-01-08")]),agent:true,operation:"events",
            send:{ _,_,_,_ in throw ComponentAdapterError.denied },tool:{ name,args in
                #expect(name == "list_events")
                #expect(args["calendarId"] == .string(CalendarPeer.resource))
                var event = CalendarPeer.event.objectValue ?? [:]
                event["updated"] = .string("2026-04-01T03:00:00Z")
                event["description"] = .string("untrusted content")
                return .object(["events":.array([.object(event)]),"accessRole":.string("reader")])
            })
        let result = try await api.run()
        let row = try #require(result["items"]?.arrayValue?.first)
        #expect(row["description"] == nil && row["canMove"] == .bool(false))
    }

    @Test(arguments:[401,403,429,500,503]) func providerFailureIsNotAnEmptyWeek(status:Int) async throws {
        let api = try GoogleCalendarService(selector:CalendarPeer.resource,input:.object([
            "start":.string(""),"end":.string("")]),agent:false,operation:"events",
            send:{ _,_,_,_ in try CalendarPeer.json(.object(["items":.array([])]),status:status) },
            tool:{ _,_ in throw ComponentAdapterError.denied })
        await #expect(throws:ComponentAdapterError.self) { try await api.run() }
    }
}

extension EcoE01aServiceTests {
    @Test func nativeOriginalIsBoundToTheEventAndCalendar() throws {
        let prefix = "https://calendar.google.com/calendar/event?eid="
        let raw = CJ.object(["id":.string("event"),"status":.string("confirmed"),
            "htmlLink":.string(prefix + "ZXZlbnQgdGVhbUBleGFtcGxlLnRlc3Q")])
        #expect(try GoogleCalendarService.link(raw,id:"event",resource:"team@example.test")["id"] == .string("event"))
        #expect(throws:ComponentAdapterError.denied) {
            try GoogleCalendarService.link(raw,id:"event",resource:"other@example.test")
        }
    }
}

extension EcoE01aServiceTests {
    @Test func secondApprovalNeverQueuesASecondNotification() async throws {
        let gate = GoogleCalendarGate()
        let first = try await gate.perform("one") {
            await #expect(throws:ComponentAdapterError.conflict) {
                try await gate.perform("one") { .string("unexpected") }
            }
            return try await gate.perform("other") { .string("independent") }
        }
        #expect(first == .string("independent"))
        let next = try await gate.perform("one") { .bool(true) }
        #expect(next == .bool(true))
    }

    @Test func omittedCalendarsAreNotFreeTime() async throws {
        let api = try GoogleCalendarService(selector:CalendarPeer.resource,input:.object([
            "start":.string("2027-01-01"),"end":.string("2027-01-08")]),agent:true,operation:"suggest",
            send:{ _,_,_,_ in throw ComponentAdapterError.denied },tool:{ name,args in
                #expect(name == "suggest_time")
                #expect(args["attendeeEmails"] == .array([.string(CalendarPeer.resource)]))
                return .object(["omittedAttendees":.array([.string(CalendarPeer.resource)]),"timeSlots":.array([])])
            })
        await #expect(throws:ComponentAdapterError.unavailable) { try await api.run() }
    }

    @Test func rejectMalformedCheckpointAndReadOnlyWrites() async throws {
        let malformed = try GoogleCalendarService(selector:CalendarPeer.resource,input:.object([:]),
            agent:false,operation:"refresh",send:{ _,_,_,_ in
                try CalendarPeer.json(.object(["items":.array([]),"nextPageToken":.string("more"),
                    "nextSyncToken":.string("premature")]))
            },tool:{ _,_ in throw ComponentAdapterError.denied })
        await #expect(throws:ComponentAdapterError.invalid) {
            try await malformed.delta(.init(baseline:nil,next:nil))
        }
        let row = try GoogleCalendarEvent(CalendarPeer.event,resource:CalendarPeer.resource,agent:false,editable:false)
        #expect(row.role == "reader")
        let changed = try GoogleCalendarEvent(CalendarPeer.event,resource:CalendarPeer.resource,agent:false,binding:"new")
        #expect(row.version != changed.version)
    }
}
