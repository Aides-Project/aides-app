import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor GoogleTaskWire {
    struct Call: Sendable {
        let method: String
        let path: [String]
        let headers: [String:String]
        let query: [String:String]
        let payload: CJ
    }
    var calls = [Call]()
    var replies: [(Int, CJ)]
    init(_ replies: [(Int,CJ)]) { self.replies = replies }

    func receive(_ request: GoogleTaskCall) throws -> CJ {
        switch request {
        case .rest(let command, let path, let query, let headers):
            let endpoint = try ServiceEndpoint(official:"https://tasks.googleapis.com/tasks/v1")
            let action = switch command {
            case .delete: "delete"
            case .post: path.last == "move" ? "update" : "create"
            case .patch: "update"
            default: "read"
            }
            let plan = try command.prepare(on:endpoint,path:path,action:action,headers:headers,profile:"googletasks")
            let body = try plan.body.map { try JSONDecoder().decode(CJ.self,from:$0) } ?? .null
            calls.append(Call(method:plan.method,path:path,headers:plan.headers,query:query,payload:body))
        case .mcp(let tool,let args):
            calls.append(Call(method:tool,path:[],headers:[:],query:[:],payload:.object(args)))
        }
        guard !replies.isEmpty else { throw ServiceTransportError.timeout }
        let (status,json) = replies.removeFirst()
        return try GoogleTaskCall.response(.init(status:status,headers:[:],body:JSONEncoder().encode(json)))
    }
}

struct EcoE02aTests {
    private static func row(_ more: [String:CJ] = [:]) -> CJ {
        .object(["id":.string("A"),"etag":.string("v1"),"title":.string("Plan"),
                 "status":.string("needsAction"),"position":.string("1")].merging(more) { _,v in v })
    }

    private static func page(_ items: [CJ], _ next: String = "") -> CJ {
        .object(["items":.array(items),"nextPageToken":.string(next)])
    }

    private func client(_ wire: GoogleTaskWire, _ fields: [String:CJ] = [:], agent: Bool = false) throws -> GoogleTaskAPI {
        try GoogleTaskAPI(selector:"L",input:.object(["resource":.string("L")].merging(fields){ _,v in v }),
                          agent:agent,today:"2028-03-01") { try await wire.receive($0) }
    }

    @Test func preservesDaysAndScansTombstones() async throws {
        let plan = Self.row(["due":.string("2028-02-29T00:00:00.000Z"),
            "deadline":.object(["date":.object(["year":.int(2028),"month":.int(3),"day":.int(2)])])])
        let deleted = CJ.object(["id":.string("D"),"deleted":.bool(true)])
        let hidden = Self.row(["id":.string("B"),"hidden":.bool(true),"status":.string("completed")])
        for (filter,count) in [("overdue",0),("all",2),("scheduled",1),("undated",1)] {
            let wire = GoogleTaskWire([(200,Self.page([deleted],"opaque")),(200,Self.page([plan,hidden]))])
            let response = try await client(wire,["filter":.string(filter)]).run("tasks")
            #expect(response["items"]?.list.count == count)
            if filter == "all" {
                #expect(response["items"]?.list.first?["scheduled"] == .string("2028-02-29"))
                #expect(response["items"]?.list.first?["deadline"] == .string("2028-03-02"))
                #expect(response["items"]?.list.last?["hidden"] == .bool(true))
            }
            let calls = await wire.calls
            #expect(calls.count == 2)
            #expect(calls.last?.query["pageToken"] == "opaque")
            #expect(calls.allSatisfy { $0.query["showHidden"] == "true" && $0.query["showDeleted"] == "true" })
        }
    }

    @Test func refusesWrongScopeAndMalformedDate() throws {
        #expect(throws:ComponentAdapterError.denied) { try client(GoogleTaskWire([]),["resource":.string("X")]) }
        #expect(throws:ComponentAdapterError.invalid) { try GoogleTaskAPI.day("2027-02-29") }
        #expect(EcoE02a.routes.filter { $0.profile == "googletasksagent" }.allSatisfy {
            $0.callers == ["agent"] && $0.action != "delete" && $0.uses == [.display,.localModel] })
        #expect(EcoE02a.routes.filter { $0.profile == "googletasks" }.allSatisfy { $0.callers == ["view"] })
    }
}

extension EcoE02aTests {
    private func target(_ row: CJ, agent: Bool = false) throws -> [String:CJ] {
        let view = try client(GoogleTaskWire([]),agent:agent).project(row)
        return ["id":.string("A"),"version":view["version"] ?? .null,"original":.string("Plan")]
    }

    @Test func guardedPatchAndReadback() async throws {
        let initial = Self.row(["due":.string("2028-01-01T00:00:00Z")])
        let after = Self.row(["title":.string("Edited"),"etag":.string("v2"),"due":.string("2028-01-01T00:00:00Z")])
        var params = try target(initial)
        params["title"] = .string("Edited")
        let wire = GoogleTaskWire([(200,initial),(200,after),(200,after)])
        let receipt = try await client(wire,params).run("edit")
        #expect(receipt["status"] == .string("verified"))
        let calls = await wire.calls
        #expect(calls.map(\.method) == ["GET","PATCH","GET"])
        #expect(calls[1].payload == .object(["title":.string("Edited")]))
        #expect(calls[1].headers["if-match"] == "\"v1\"")
        #expect(calls.allSatisfy { $0.path == ["lists","L","tasks","A"] })

        let stale = GoogleTaskWire([(200,after)])
        await #expect(throws:ComponentAdapterError.conflict) { try await client(stale,params).run("edit") }
        #expect(await stale.calls.count == 1)
        let offline = GoogleTaskWire([(200,initial)])
        await #expect(throws:ServiceTransportError.timeout) { try await client(offline,params).run("edit") }
        #expect(await offline.calls.map(\.method) == ["GET","PATCH"])
    }

    @Test func createAndSubtaskAreSingleWrites() async throws {
        let scheduled = Self.row(["due":.string("2028-02-28T00:00:00Z"),"deadline":.object([
            "date":.object(["year":.int(2028),"month":.int(2),"day":.int(29)])])])
        let wire = GoogleTaskWire([(200,scheduled),(200,scheduled)])
        _ = try await client(wire,["title":.string("Plan"),"scheduled":.string("2028-02-28"),
                                   "deadline":.string("2028-02-29")]).run("create")
        let calls = await wire.calls
        #expect(calls.map(\.method) == ["POST","GET"])
        #expect(calls.first?.payload["deadline"] == scheduled["deadline"])
        #expect(calls.first?.payload["due"] == .string("2028-02-28T00:00:00.000Z"))
        let child = Self.row(["id":.string("child"),"parent":.string("A")])
        let parent = Self.row()
        let sub = GoogleTaskWire([(200,parent),(200,child),(200,child)])
        var params = try target(parent)
        params["title"] = .string("Plan")
        _ = try await client(sub,params).run("subtask")
        #expect(await sub.calls[1].query == ["parent":"A"])
        let denial = GoogleTaskWire([(200,Self.page([child]))])
        await #expect(throws:ComponentAdapterError.denied) { try await client(denial,params).run("delete") }
        #expect(await denial.calls.count == 1)
    }

    @Test func completionCannotBeConfirmedByNextInstance() async throws {
        let open = Self.row()
        let done = Self.row(["status":.string("completed"),"etag":.string("v2")])
        let next = Self.row(["id":.string("next")])
        let wire = GoogleTaskWire([(200,open),(200,next)])
        let params = try target(open)
        await #expect(throws:ComponentAdapterError.unknown) { try await client(wire,params).run("complete") }
        let ok = GoogleTaskWire([(200,open),(200,done),(200,done),(200,done),(200,open),(200,open)])
        _ = try await client(ok,params).run("complete")
        _ = try await client(ok,target(done)).run("reopen")
        #expect(await ok.calls.map(\.method) == ["GET","PATCH","GET","GET","PATCH","GET"])
        #expect(await ok.calls[4].payload["completed"] == .null)
    }

    @Test func agentVerifiesListBeforeFetchingById() async throws {
        let open = Self.row(["taskListId":.string("L"),"lastModified":.string("2028-02-29T10:00:00Z")])
        let done = Self.row(["taskListId":.string("L"),"completed":.bool(true),
                             "lastModified":.string("2028-02-29T11:00:00Z")])
        let page = CJ.object(["tasks":.array([open])])
        let wire = GoogleTaskWire([(200,page),(200,open),(200,done),(200,done)])
        let params = try target(open,agent:true)
        _ = try await client(wire,params,agent:true).run("complete")
        let calls = await wire.calls
        #expect(calls.map(\.method) == ["list_tasks","get_task","complete_task","get_task"])
        #expect(calls.first?.payload["filter"]?["taskListId"] == .string("L"))
        #expect(calls[2].payload == .object(["taskId":.string("A")]))
        let mismatched = Self.row(["taskListId":.string("X"),"lastModified":.string("2028-02-29T10:00:00Z")])
        let other = GoogleTaskWire([(200,.object(["tasks":.array([mismatched])]))])
        await #expect(throws:ComponentAdapterError.denied) { try await client(other,params,agent:true).run("complete") }
        #expect(await other.calls.map(\.method) == ["list_tasks"])
    }

    @Test func paginationCyclesAndProviderFailures() async throws {
        let wire = GoogleTaskWire([(200,Self.page([],"a")),(200,Self.page([],"a"))])
        await #expect(throws:ComponentAdapterError.invalid) { try await client(wire).run("tasks") }
        for status in [401,403,429,500,503] {
            let denied = GoogleTaskWire([(status,.object([:]))])
            await #expect(throws:ComponentAdapterError.self) { try await client(denied).run("tasks") }
            #expect(await denied.calls.count == 1)
        }
    }

    @Test func moveAndDeleteVerifyOriginalList() async throws {
        let task = Self.row(), params = try target(task)
        let move = GoogleTaskWire([(200,task),(200,task),(200,task),(200,Self.page([task]))])
        _ = try await client(move,params).run("move")
        #expect(await move.calls[1].path == ["lists","L","tasks","A","move"])
        let remove = GoogleTaskWire([(200,Self.page([task])),(200,task),(204,.null),(404,.null),
                                     (200,.object(["id":.string("L")]))])
        let result = try await client(remove,params).run("delete")
        #expect(result["status"] == .string("deleted"))
        #expect(await remove.calls.map(\.method) == ["GET","GET","DELETE","GET","GET"])
    }
}

extension EcoE02aTests {
    @Test func directoryIsAnIndependentAgentGrant() async throws {
        let wire = GoogleTaskWire([(200,.object(["hasMoreItems":.bool(true),"taskLists":.array([
            .object(["id":.string("~default"),"title":.string("Work")]),
            .object(["id":.string("L"),"title":.string("Work")])])]))])
        let input = CJ.object(["resource":.string("~lists")])
        let api = try GoogleTaskAPI(selector:"~lists",input:input,agent:true,today:"2028-03-01") {
            try await wire.receive($0)
        }
        await #expect(throws:ComponentAdapterError.denied) { try await api.run("tasks") }
        await #expect(throws:ComponentAdapterError.denied) { try await client(wire,agent:true).run("directory") }
        let result = try await api.run("directory")
        #expect(result["status"] == .string("partial"))
        #expect(result["items"]?.list.count == 2)
        #expect(await wire.calls.map(\.method) == ["list_task_lists"])
    }

    @Test func nativeListPickerIncludesContinuationOnlyAndNoModelMetadata() async throws {
        let lists: [CJ] = (0..<26).map { i in .object(["id":.string("list"+String(i)),"title":.string("Work")]) }
        let wire = GoogleTaskWire([(200,Self.page(lists))])
        let api = try GoogleTaskAPI(selector:nil,input:.object([:]),agent:false,today:"2028-03-01") {
            try await wire.receive($0)
        }
        let rows = try await api.run("lists")
        #expect(rows["items"]?.list.first?["next"] == .string("25"))
        #expect(rows["account"] == nil)
        #expect(await wire.calls.first?.path == ["users","@me","lists"])
    }
}
