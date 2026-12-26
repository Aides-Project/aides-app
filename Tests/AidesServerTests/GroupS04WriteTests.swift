import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor ConfluenceReplay {
    typealias F = ConfluenceFixture
    enum Change { case revision, restriction, collaboration, lostReceipt, moved, unknown }
    var change: Change?
    var writes = [CJ]()
    var child: CJ?
    var current: CJ?
    func simulate(_ change: Change) { self.change = change }

    func run(_ command: ServiceCommand, path: [String], query: [URLQueryItem]) throws -> CJ {
        let method = try command.prepare(on:ServiceEndpoint(official:ConfluenceScope.origin),path:path,
            action:path.last == "pages" ? "create" : "update",headers:[:],profile:"confluence")
        if method.mutating {
            let data = try ComponentJSONDocument.decode(#require(method.body),path:"replay")
            let status = try #require(data["status"]?.stringValue)
            let body = try ConfluenceDocument(#require(data["body"]?["value"]?.stringValue))
            let version = data["version"]?["number"]?.intValue ?? 1
            let id = data["id"]?.stringValue ?? "55"
            #expect(path.prefix(6) == ["ex","confluence",F.site,"wiki","api","v2"])
            if method.method == "POST" {
                #expect(data["parentId"] == .string("33") && data["spaceId"] == .string("22"))
                #expect(status == "draft" && path.last == "pages")
            } else {
                #expect(method.method == "PUT" && path.last == id && status == "current")
            }
            writes.append(data)
            let page = try F.page(id,state:status,version:version,body:body.plain)
            if id == "44" { current = page } else { child = page }
            if change == .lostReceipt { throw ServiceTransportError.connection }
            if change == .unknown { return .object(["id":.string(id)]) }
            return page
        }
        switch path.last {
        case "ancestors":
            if path.dropLast().last == "33" { return .object(["results":.array([])]) }
            return F.hierarchy
        case "restriction-state":
            return .object(["state":.string(change == .restriction ? "VIEW_RESTRICTED" : "OPEN")])
        case "permissions": return .object(["results":.array([])])
        case "44":
            if let current { return current }
            if change == .collaboration && query.contains(.init(name:"get-draft",value:"true")) {
                return try F.page(state:"draft",body:"Concurrent edit")
            }
            return try F.page(version:change == .revision ? 3 : 2,parent:change == .moved ? "88" : "33")
        case "55":
            guard let child, query.contains(.init(name:"status",value:child["status"]?.text)) else { throw ConfluenceMissing() }
            return child
        default: return try F.discovery(path)
        }
    }

    nonisolated func api(_ op: String, _ input: [String:String], binding: String = "one") throws -> ConfluenceAPI {
        ConfluenceAPI(scope:try F.scope(op,input,binding:binding)) { command,path,query in
            try await self.run(command,path:path,query:query)
        }
    }

    nonisolated func review(_ mode: String, id: String) async throws -> [String:String] {
        let reader = try api("review",["id":id,"mode":mode])
        let output = try await reader.preview(reader.authorize())
        let row = try #require(output["items"]?.list.first)
        return ["id":id,"version":row["version"]?.text ?? "","title":"Review","body":"Next",
                "visibility":row["visibility"]?.text ?? "","review":row["review"]?.text ?? ""]
    }
}

struct GroupS04WriteTests {
    typealias F = ConfluenceFixture

    @Test func draftIsNotPublishedOrAutomaticallyRetried() async throws {
        let service = ConfluenceReplay()
        let fields = try await service.review("save",id:"33")
        let save = try service.api("save",fields)
        let output = try await save.commit(save.authorize())
        #expect(output["items"]?.list.first?["state"] == .string("draft"))
        #expect(await service.writes.count == 1)
        await #expect(throws:ComponentAdapterError.conflict) { try await save.commit(F.range) }
        var approved = try await service.review("publish",id:"55")
        approved["body"] = "Unapproved"
        let changed = try service.api("publish",approved)
        await #expect(throws:ComponentAdapterError.conflict) { try await changed.commit(F.range) }
        #expect(await service.writes.count == 1)
        approved["body"] = "Next"
        let publish = try service.api("publish",approved)
        let live = try await publish.commit(publish.authorize())
        #expect(live["items"]?.list.first?["state"] == .string("current"))
        #expect(await service.writes.count == 2)
        await #expect(throws:ConfluenceMissing.self) { try await publish.commit(F.range) }
        #expect(await service.writes.count == 2)
    }

    @Test func appendRejectsReviewDrift() async throws {
        for change in [ConfluenceReplay.Change.collaboration,.restriction,.moved,.revision] {
            let service = ConfluenceReplay()
            let approval = try await service.review("update",id:"44")
            await service.simulate(change)
            let api = try service.api("update",approval)
            await #expect(throws:ComponentAdapterError.self) { try await api.commit(F.range) }
            #expect(await service.writes.isEmpty)
        }
        let service = ConfluenceReplay()
        let approval = try await service.review("update",id:"44")
        let rebound = try service.api("update",approval,binding:"two")
        await #expect(throws:ComponentAdapterError.conflict) { try await rebound.commit(F.range) }
        #expect(await service.writes.isEmpty)
        let api = try service.api("update",approval)
        let output = try await api.commit(api.authorize())
        #expect(output["items"]?.list.first?["body"] == .string("Decision\nNext"))
        #expect(output["items"]?.list.first?["version"] == .string("3"))
        await #expect(throws:ComponentAdapterError.conflict) { try await api.commit(F.range) }
        #expect(await service.writes.count == 1)
    }

    @Test func interruptedWriteMustReconcile() async throws {
        let service = ConfluenceReplay()
        let approval = try await service.review("update",id:"44")
        await service.simulate(.lostReceipt)
        let api = try service.api("update",approval)
        await #expect(throws:ServiceTransportError.connection) { try await api.commit(F.range) }
        let readback = try service.api("detail",["id":"44"])
        let output = try await readback.detail(F.range)
        #expect(output["items"]?.list.first?["version"] == .string("3"))
        await #expect(throws:ComponentAdapterError.conflict) { try await api.commit(F.range) }
        #expect(await service.writes.count == 1)
    }

    @Test func expiresAndRecoversWithoutReplaying() async throws {
        let gate = ConfluenceGate(), now = ContinuousClock.now
        let review = try await gate.issue("checked",now:now)
        await #expect(throws:ComponentAdapterError.conflict) {
            try await gate.consume(review,matching:"checked",now:now + .seconds(600))
        }
        for failure in [ServiceTransportError.connection,.timeout] {
            let api = ConfluenceAPI(scope:try F.scope("recent")) { _,_,_ in throw failure }
            let output = try await GroupS04.run(api)
            #expect(output["status"] == .string("offline") && output["items"] == .array([]))
        }
        let blocked = ConfluenceAPI(scope:try F.scope("recent")) { _,_,_ in throw ConfluenceRetry(seconds:10) }
        #expect(try await GroupS04.run(blocked)["retryAfter"] == .int(10))
        let recovered = ConfluenceAPI(scope:try F.scope("recent")) { _,path,_ in
            if path.last == "search" { return F.hits([]) }
            return try F.discovery(path)
        }
        #expect(try await GroupS04.run(recovered)["status"] == .string("empty"))
    }

    @Test func noBodyRequestedForOutOfScopePage() async throws {
        let api = ConfluenceAPI(scope:try F.scope("detail",["id":"44"])) { _,path,query in
            #expect(!query.contains(where:{ $0.name == "body-format" }))
            if path.last == "ancestors" { return F.hierarchy }
            return try F.page(parent:"99")
        }
        await #expect(throws:ComponentAdapterError.denied) { try await api.detail(F.range) }
    }

    @Test func decodeAndPause() async throws {
        func reply(_ status: Int, _ json: String) -> ServiceResponse {
            .init(status:status,headers:["content-type":"application/json","retry-after":"10"],body:Data(json.utf8))
        }
        #expect(try GroupS04.decode(reply(200,"[]"),sites:true) == .array([]))
        #expect(throws:ComponentAdapterError.invalid) { try GroupS04.decode(reply(200,#"{"id":1,"id":2}"#)) }
        #expect(throws:ComponentAdapterError.denied) { try GroupS04.decode(reply(401,"")) }
        #expect(throws:ComponentAdapterError.conflict) { try GroupS04.decode(reply(409,"")) }
        #expect(throws:ConfluenceRetry(seconds:10)) { try GroupS04.decode(reply(429,"")) }
        let gate = ConfluenceGate(), generation = UUID(), now = ContinuousClock.now
        await gate.pause(generation,seconds:10,now:now)
        await #expect(throws:ConfluenceRetry(seconds:10)) { try await gate.waitIfLimited(generation,now:now) }
        try await gate.waitIfLimited(UUID(),now:now)
        try await gate.waitIfLimited(generation,now:now + .seconds(11))
    }
}
