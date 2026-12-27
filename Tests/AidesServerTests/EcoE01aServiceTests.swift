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

private actor CalendarSelectionPeer {
    private(set) var writes = 0
    let stale: Bool
    init(stale: Bool) { self.stale = stale }

    func run(_ name: String, _ args: [String:CJ]) throws -> CJ {
        guard let selector = args["calendarId"]?.stringValue,
              [CalendarPeer.resource, "other@example.test"].contains(selector) else { throw ComponentAdapterError.denied }
        var event = CalendarPeer.event.objectValue ?? [:]
        let day = writes == 0 ? "2027-01-06" : "2027-01-08"
        event["start"] = .object(["dateTime":.string(day + "T09:00:00+09:00"), "timeZone":.string("Asia/Tokyo")])
        event["end"] = .object(["dateTime":.string(day + "T10:00:00+09:00"), "timeZone":.string("Asia/Tokyo")])
        event["updated"] = .string(writes > 0 || (name == "get_event" && stale) ?
            "2026-12-20T11:00:00Z" : "2026-12-19T11:00:00Z")
        if name == "list_events" {
            #expect(args["startTime"] == .string("2027-01-04T00:00:00+09:00"))
            return .object(["events":.array([.object(event)]), "accessRole":.string("writer")])
        }
        #expect(args["eventId"] == .string("review_1") && selector == CalendarPeer.resource)
        if name == "get_event" { return .object(event) }
        guard name == "update_event" else { throw ComponentAdapterError.denied }
        #expect(args["startTime"] == .string("2027-01-08T09:00:00+09:00"))
        #expect(args["timeZone"] == .string("Asia/Tokyo"))
        writes += 1
        return .object(["id":.string("review_1")])
    }
}

extension EcoE01aServiceTests {
    @Test(arguments: ["reordered", "otherCalendar", "otherBinding", "stale", "readOnly"])
    func agentRechecksSameNamedCalendarEvent(_ mode: String) async throws {
        let peer = CalendarSelectionPeer(stale: mode == "stale")
        let primary = CalendarPeer.resource
        let other = "other@example.test"
        let week: CJ = .object(["start":.string("2027-01-04T00:00:00+09:00"),
                                "end":.string("2027-01-11T00:00:00+09:00")])
        func service(_ selector: String, _ operation: String, _ input: CJ, _ binding: String) throws -> GoogleCalendarService {
            try GoogleCalendarService(selector: selector, input: input, agent: true, operation: operation,
                binding: binding, canWrite: mode != "readOnly", send: { _,_,_,_ in throw ComponentAdapterError.denied },
                tool: { try await peer.run($0, $1) })
        }
        var rows = [String:CJ]()
        for selector in mode == "reordered" ? [other, primary] : [primary, other] {
            let page = try await service(selector, "events", week, "A").run()
            let item = try #require(page["items"]?.arrayValue?.first)
            #expect(item["resource"] == .string(selector) && item["zone"] == .string("Asia/Tokyo"))
            rows[selector] = item
        }
        #expect(rows[primary]?["version"] != rows[other]?["version"])
        let row = try #require(rows[mode == "otherCalendar" ? other : primary])
        let proposal: CJ = .object(["id":try #require(row["id"]), "version":try #require(row["version"]),
            "scope":.string("single"), "title":.string("Design"), "guests":.int(0), "notify":.string("all"),
            "previousStart":try #require(row["start"]), "previousEnd":try #require(row["end"]),
            "start":.string("2027-01-08T09:00:00+09:00"), "end":.string("2027-01-08T10:00:00+09:00")])
        let change = try service(primary, "move", proposal, mode == "otherBinding" ? "B" : "A")
        if mode == "reordered" {
            let result = try await change.run()
            #expect(result["status"] == .string("verified") && result["resource"] == .string(primary))
            #expect(await peer.writes == 1)
        } else {
            await #expect(throws: mode == "readOnly" ? ComponentAdapterError.denied : .conflict) { try await change.run() }
            #expect(await peer.writes == 0)
        }
    }
}

