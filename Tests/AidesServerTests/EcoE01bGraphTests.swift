import AidesCore
import Foundation
import Testing
@testable import AidesServer

actor OutlookCalendarPeer {
    struct Step: Sendable {
        let method: String
        let path: String
        let status: Int
        let json: CJ
        let link: String?
        init(_ method: String, _ path: String, _ reply: CJ, _ status: Int = 200, link: String? = nil) {
            self.method = method
            self.path = path
            self.json = reply
            self.status = status
            self.link = link
        }
    }

    var steps: [Step]
    var sent = [CJ]()
    init(_ steps: [Step]) { self.steps = steps }
    func respond(_ method: ServiceCommand, _ path: [String], _ query: [URLQueryItem], _ link: String?) throws -> ServiceResponse {
        guard !steps.isEmpty else { throw ComponentAdapterError.failed }
        let step = steps.removeFirst()
        let plan = try method.prepare(on:ServiceEndpoint(official:OutlookCalendarGraph.base),path:path,
                                      action:step.method == "DELETE" ? "delete":"update",headers:OutlookCalendarGraph.headers)
        #expect(step.method == plan.method)
        #expect(step.path == path.joined(separator:"/"))
        #expect(step.link == link)
        if link != nil { #expect(query.isEmpty) }
        if link == nil, path.last == "delta" {
            #expect(query.map(\.name) == ["startDateTime","endDateTime"])
        }
        if let body = plan.body { sent.append(try JSONDecoder().decode(CJ.self,from:body)) }
        return ServiceResponse(status:step.status,headers:["content-type":"application/json"],
                               body:step.json == .null ? Data() : try JSONEncoder().encode(step.json))
    }

    nonisolated func api(write: Bool = true) -> OutlookCalendarGraph {
        .init(resource:"cal1",binding:"A",subject:"user1",write:write) { command,path,query,link in
            try await self.respond(command,path,query,link)
        }
    }
}

extension EcoE01bTests {
    static let calendar: CJ = .object(["id":.string("cal1"),"name":.string("Work"),"isDefaultCalendar":.bool(true),"canEdit":.bool(true)])
    static let window = "me/calendars/cal1/calendarView"
    static let delta = "me/calendarView/delta"
    static let next = "https://graph.microsoft.com/v1.0/me/calendarView/delta?$skiptoken=q%2B3"
    static let last = "https://graph.microsoft.com/v1.0/me/calendarView/delta?$deltatoken=v2"
    static let primary = OutlookCalendarPeer.Step("GET","me/calendar",calendar)

    @Test func boundedCalendarSelectionAndBusyProjection() async throws {
        let list: CJ = .object(["value":.array([Self.calendar,.object(["id":.string("Cal2"),"name":.string("Work"),
            "isDefaultCalendar":.bool(false),"canEdit":.bool(false)])])])
        let events: CJ = .object(["value":.array([Self.event(),Self.event(["id":.string("other"),"isCancelled":.bool(true)])])])
        let peer = OutlookCalendarPeer([.init("GET","me/calendars",list),.init("GET","me/calendars/cal1",Self.calendar),
                                        .init("GET",Self.window,events)])
        let api = peer.api()
        let items = try await api.calendars(offset:0)["items"]?.arrayValue
        #expect(items?.count == 2)
        #expect(items?.last?["id"] == .string("Cal2"))
        let busy = try await api.events(OutlookInterval("2027-03-14","2027-03-15"),offset:0,masters:false,busy:true)
        #expect(busy["items"]?.arrayValue?.count == 1)
        #expect(busy["items"]?.arrayValue?.first?["title"] == nil)
        #expect(await peer.steps.isEmpty)
    }

    @Test func deltaCursorsPinOriginSubjectCalendarAndQuery() throws {
        let api = OutlookCalendarPeer([]).api()
        let path = ["me","calendarView","delta"]
        let next = Self.next
        for link in [next + "&$select=id",next + "&$skiptoken=B",next + "#x",
                     next.replacingOccurrences(of:"/me/",with:"/users/other/"),
                     next.replacingOccurrences(of:"graph.microsoft.com",with:"not.example.org"),
                     Self.last] {
            #expect(throws:(any Error).self) { try api.cursor(link,path:path,query:[]) }
        }
        #expect(try api.cursor(next,path:path,query:[]) == "/v1.0/me/calendarView/delta?$skiptoken=q%2B3")
        #expect(throws:(any Error).self) {
            try api.cursor("https://graph.microsoft.com/v1.0/me/calendars/Cal1/calendarView?$skip=2",
                           path:["me","calendars","cal1","calendarView"],query:[])
        }
    }

    @Test func stagedDeltaRetainsExceptionsAndAppliesCancellationsBeforePublication() async throws {
        let first: CJ = .object(["value":.array([Self.event(),Self.event(["id":.string("deleted")]),
                                                  Self.event(["id":.string("cancelled")])]),"@odata.nextLink":.string(Self.next)])
        let last: CJ = .object(["value":.array([
            .object(["id":.string("deleted"),"@removed":.object(["reason":.string("deleted")])]),
            .object(["id":.string("cancelled"),"isCancelled":.bool(true)])
        ]),"@odata.deltaLink":.string(Self.last)])
        let peer = OutlookCalendarPeer([Self.primary,.init("GET",Self.delta,first),Self.primary,
                                        .init("GET",Self.delta,last,link:Self.next),Self.primary,
                                        .init("GET",Self.delta,.null,410,link:Self.last)])
        let api = peer.api()
        let range = try OutlookInterval("2027-03-14","2027-03-15")
        var state = SyncCheckpoint(lock:"isolated",queryVersion:"v1",mode:.delta,selector:"cal1")
        try await state.accept(api.syncPage(range:range,cursor:state.cursor,primary:true))
        #expect(state.committed == nil)
        try await state.accept(api.syncPage(range:range,cursor:state.cursor,primary:true))
        try state.publish()
        #expect(state.committed?.rows.count == 1)
        #expect(state.committed?.rows["occ-2"]?["title"] == .string("Review"))
        try await state.accept(api.syncPage(range:range,cursor:state.cursor,primary:true))
        #expect(state.cursor.baseline == nil)
        #expect(state.committed?.rows.count == 1)
        #expect(await peer.steps.isEmpty)
    }

    @Test func secondaryCalendarsNeverUsePrimaryDelta() async throws {
        let peer = OutlookCalendarPeer([.init("GET",Self.window,.object(["value":.array([Self.event()])]))])
        let range = try OutlookInterval("2027-03-14","2027-03-15")
        let page = try await peer.api().syncPage(range:range,cursor:.init(baseline:nil,next:nil),primary:false)
        guard case .page(let items,nil,nil) = page else { Issue.record("No primary delta expected"); return }
        #expect(items.count == 1)
        let denied = OutlookCalendarPeer([.init("GET","me/calendar",.object(["id":.string("cal2")]))])
        await #expect(throws: ComponentAdapterError.conflict) {
            try await denied.api().syncPage(range:range,cursor:.init(baseline:nil,next:nil),primary:true)
        }
    }
}
