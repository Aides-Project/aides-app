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
