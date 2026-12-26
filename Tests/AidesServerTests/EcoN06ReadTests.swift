import AidesCore
import Foundation
import Testing
@testable import AidesServer

enum TodoistFixture {
    static let generation = UUID()
    static let now = Date(timeIntervalSince1970: 1_735_689_600)
    static let user = CJ.object(["id":.string("42"),"tz_info":.object(["timezone":.string("America/Los_Angeles")])])
    static func project(_ id: String, role: String = "READ_WRITE") -> CJ {
        .object(["id":.string(id),"name":.string("Thesis"),"role":.string(role),"is_archived":.bool(false),
                 "is_deleted":.bool(false),"is_frozen":.bool(false)])
    }
    static func task(_ id: String = "t", project: String = "a", due: String = "2025-01-01T00:00:00Z",
                     done: Bool = false, recurring: Bool = false) -> CJ {
        .object(["id":.string(id), "project_id":.string(project), "updated_at":.string("2024-12-15T10:00:00Z"),
                 "checked":.bool(done), "is_deleted":.bool(false), "content":.string("Paper"),
                 "description":.string("Private"), "priority":.int(4), "labels":.array([.string("lab")]),
                 "due":.object(["date":.string(due),"is_recurring":.bool(recurring),
                                "string":.string(recurring ? "every day" : "Dec 31")])])
    }
    static func api(_ op: String, input: [String:String] = [:], caller: String = "view",
                    generation: UUID = generation,
                    send: @escaping @Sendable ([String], [URLQueryItem], CJ?) async throws -> CJ) throws -> TodoistAPI {
        var data = input.mapValues(CJ.string)
        data["resource"] = .string("a")
        let scope = try TodoistScope(operation:op,input:.object(data),caller:caller,selector:"a",
            settings:.object(["resources":.array([.string("a"),.string("b")])]),
            subject:"42",generation:generation,scopes:["read","write","add"])
        return TodoistAPI(scope:scope,now:now,send:send)
    }
}

struct EcoN06ReadTests {
    typealias F = TodoistFixture

    @Test func boundedPaginationAndWidget() async throws {
        let api = try F.api("tasks",caller:"widget") { path,query,body in
            #expect(body == nil)
            if path == ["user"] { return F.user }
            if path == ["projects","a"] { return F.project("a") }
            #expect(path == ["tasks"])
            #expect(query.contains(.init(name:"project_id",value:"a")))
            if query.contains(.init(name:"cursor",value:"next")) {
                return .object(["results":.array([F.task(),F.task("future",due:"2025-01-02")]),"next_cursor":.null])
            }
            return .object(["results":.array([F.task(),F.task("past",due:"2024-12-30")]),"next_cursor":.string("next")])
        }
        let result = try await api.read()
        #expect(result["status"] == .string("ok"))
        #expect(result["items"]?.list.count == 2)
        #expect(result["items"]?.list.first?["due"] == .string("2024-12-30"))
        #expect(result["items"]?.list.first?["notes"] == nil)
    }

    @Test func crossProjectAndCursorRefusal() async throws {
        let api = try F.api("tasks") { path,_,_ in
            if path == ["user"] { return F.user }
            if path == ["projects","a"] { return F.project("a") }
            return .object(["results":.array([F.task(project:"b")]),"next_cursor":.null])
        }
        await #expect(throws: ComponentAdapterError.denied) { try await api.read() }
        let loop = try F.api("tasks") { _,_,_ in .object(["results":.array([]),"next_cursor":.string("loop")]) }
        await #expect(throws: ComponentAdapterError.invalid) {
            try await loop.list("tasks",key:"project_id",id:"a")
        }
    }

    @Test func scopedAgentRanking() async throws {
        let api = try F.api("tasks",input:["period":"today","label":"lab","search":"paper"],caller:"agent") { path,_,_ in
            if path == ["user"] { return F.user }
            if path == ["projects","a"] { return F.project("a") }
            return .object(["results":.array([F.task(),F.task("tomorrow",due:"2025-01-01")]),"next_cursor":.null])
        }
        let rows = try #require(try await api.read()["items"]?.list)
        #expect(rows.count == 1)
        #expect(rows.first?["priority"] == .string("P1"))
        #expect(rows.first?["notes"] == nil)
        #expect(try TodoistAPI.day(.object(["date":.string("2025-01-01T00:30:00"),
            "timezone":.string("Asia/Shanghai")]),zone:.gmt) == "2024-12-31")
    }
}
