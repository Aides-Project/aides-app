import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor ZoomWire {
    var replies: [ServiceResponse]
    var requests = [(String,String,[String:String],CJ?)]()
    init(_ values: [(Int,CJ)]) throws {
        replies = try values.map { status, body in
            ServiceResponse(status:status, headers:["content-type":"application/json"],body:try JSONEncoder().encode(body))
        }
    }
    func send(_ command: ServiceCommand,_ path: [String],_ query: [URLQueryItem]) throws -> ServiceResponse {
        let endpoint = try ServiceEndpoint(official:"https://api.zoom.us/v2")
        let action: String
        switch command {
        case .post: action = "create"
        case .patch: action = "update"
        case .delete: action = "delete"
        default: action = "read"
        }
        let plan = try command.prepare(on:endpoint,path:path,action:action,headers:[:],profile:"zoom")
        let url = try endpoint.url(segments:path,query:query)
        let body = try plan.body.map { try ComponentJSONDocument.decode($0,path:"zoom") }
        requests.append((plan.method,url.path,Dictionary(uniqueKeysWithValues:query.map { ($0.name,$0.value ?? "") }),body))
        guard !replies.isEmpty else { throw ComponentAdapterError.unavailable }
        return replies.removeFirst()
    }
}

struct EcoN19APITests {
    let me: CJ = .object(["id":.string("user"),"account_id":.string("org"),"status":.string("active")])
    let start = "2030-01-11T09:00:00Z", moved = "2030-01-11T09:30:00Z"
    func body(_ time: String?, type: Int = 8) -> CJ {
        var slots: [CJ] = [.object(["occurrence_id":.string("2"),"status":.string("available"),
            "start_time":.string("2030-01-18T09:00:00Z")])]
        if let time {
            slots.append(.object(["occurrence_id":.string("1"),"status":.string("available"),"start_time":.string(time)]))
        }
        return .object(["id":.int(123456789), "host_id":.string("user"), "type":.int(type), "duration":.int(30),
            "uuid":.string("abc=="), "topic":.string("Review"), "timezone":.string("UTC"), "occurrences":.array(slots),
            "status":.string("waiting"),"start_time":.string(time ?? start)])
    }
    func draft() throws -> [String:CJ] {
        let meeting = try ZoomMeeting(body(start),owner:ZoomOwner("org:user"))
        var row = try #require(meeting.row.objectValue)
        row["scope"] = .string("single")
        row["occurrence"] = .string("1")
        return row
    }
    private func api(_ input: [String:CJ],_ wire: ZoomWire) throws -> ZoomAPI {
        try ZoomAPI(owner:ZoomOwner("org:user"),input:.object(input),now:ZoomTime.parse("2027-01-01T09:00:00Z"),
                    send:{ try await wire.send($0,$1,$2) })
    }

    @Test func oneOccurrenceOnly() async throws {
        let wire = try ZoomWire([(200,me),(200,body(start)),(204,.null),(200,body(moved))])
        var request = try draft()
        request["move"] = .string("+30")
        let reply = try await api(request,wire).execute("reschedule")
        let requests = await wire.requests
        #expect(requests.map { $0.0 } == ["GET","GET","PATCH","GET"])
        #expect(requests[2].1 == "/v2/meetings/123456789")
        #expect(requests[2].2 == ["occurrence_id":"1"])
        #expect(requests[2].3 == .object(["start_time":.string(moved)]))
        #expect(reply["items"]?.list.first?["start"] == .string(moved))
    }

    @Test func cancelTwiceStopsBeforeSecondWrite() async throws {
        let wire = try ZoomWire([(200,me),(200,body(start)),(204,.null),(200,body(nil)),(200,me),(200,body(nil))])
        let remote = try api(draft(),wire)
        _ = try await remote.execute("cancel")
        await #expect(throws:ComponentAdapterError.conflict) { try await remote.execute("cancel") }
        let writes = await wire.requests.filter { $0.0 == "DELETE" }
        #expect(writes.count == 1)
        #expect(writes.first?.2 == ["occurrence_id":"1","cancel_meeting_reminder":"true"])
    }

    @Test func neverDowngradeMissingOccurrenceToEntireSeries() async throws {
        var request = try draft()
        request["occurrence"] = .string("")
        let wire = try ZoomWire([(200,me),(200,body(start))])
        let remote = try api(request,wire)
        await #expect(throws:ComponentAdapterError.denied) { try await remote.execute("cancel") }
        #expect(await wire.requests.count == 2)
    }

    @Test func createAndVerifyWithNoInvitation() async throws {
        let item = body(start,type:2)
        let wire = try ZoomWire([(200,me),(201,item),(200,item)])
        let remote = try api(["topic":.string("Review"),"minutes":.string("30"),
                              "zone":.string("UTC"),"start":.string(start)],wire)
        _ = try await remote.execute("create")
        let writes = await wire.requests
        #expect(writes.map { $0.0 } == ["GET","POST","GET"])
        #expect(writes[1].1 == "/v2/users/me/meetings")
        #expect(writes[1].3?["settings"]?["waiting_room"] == .bool(true))
        #expect(writes[1].3?["settings"]?["meeting_invitees"] == nil)
    }

    @Test func materialNotReadyAndRestrictedAccess() async throws {
        let data: CJ = .object(["host_id":.string("user"),"account_id":.string("org"),"meeting_id":.string("abc=="),
            "can_download":.bool(false),"download_restriction_reason":.string("NOT_READY")])
        let wire = try ZoomWire([(200,me),(200,data),(200,me),(403,.null)])
        let remote = try api(draft(),wire)
        let result = try await remote.execute("transcript")
        #expect(result["items"]?.list.first?["status"] == .string("pending"))
        await #expect(throws:ComponentAdapterError.denied) { try await remote.execute("summary") }
    }

    @Test func widgetOrdersAcrossPagesAndDiscardsDuplicates() async throws {
        let tail: CJ = .object(["meetings":.array([body(moved),body(start)]),"next_page_token":.string("")])
        let head: CJ = .object(["meetings":.array([body(moved)]),"next_page_token":.string("page2")])
        let wire = try ZoomWire([(200,me),(200,head),(200,tail)])
        let result = try await api([:],wire).execute("next")
        #expect(result["items"]?.list.first?["start"] == .string(start))
        #expect(result["items"]?.list.count == 1)
        #expect(await wire.requests.last?.2["next_page_token"] == "page2")
    }

    @Test func previewResolvesElapsedTimeAndScope() throws {
        var input = try draft()
        input["move"] = .string("+30")
        let owner = try ZoomOwner("org:user")
        let preview = try EcoN19.preview(.object(input),owner:owner,op:"reschedule",now:.distantPast)
        #expect(preview.contains("单场 1"))
        #expect(preview.contains(start + " → " + moved))
        input["scope"] = .string("series")
        #expect(throws:ComponentAdapterError.denied) {
            try EcoN19.preview(.object(input),owner:owner,op:"reschedule",now:.distantPast)
        }
    }

    @Test func lostReadbackAndRateLimits() async throws {
        let wire = try ZoomWire([(200,me),(200,body(start)),(204,.null),(200,body(start))])
        let remote = try api(draft(),wire)
        await #expect(throws:ComponentAdapterError.unknown) { try await remote.execute("cancel") }
        #expect(await wire.requests.filter { $0.0 == "DELETE" }.count == 1)
        for status in [401,403,429,500,503] {
            let mock = try ZoomWire([(200,me),(status,.null)])
            let client = try api(draft(),mock)
            await #expect(throws:ComponentAdapterError.self) { try await client.execute("cancel") }
            let sent = await mock.requests
            #expect(sent.map { $0.0 } == ["GET","GET"])
        }
    }
}
