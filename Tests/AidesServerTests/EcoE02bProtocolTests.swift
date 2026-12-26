import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor TaskGraphPlayback {
    private var replies: [ServiceResponse]
    private(set) var requests = [URLRequest]()
    init(_ replies: [ServiceResponse]) { self.replies = replies }

    func send(_ command: ServiceCommand, _ path: [String], _ query: [URLQueryItem], _ next: String?) throws -> ServiceResponse {
        let endpoint = try ServiceEndpoint(official:"https://graph.microsoft.com/v1.0")
        let action: String
        switch command {
        case .get: action = "read"
        case .post: action = "create"
        case .patch: action = "update"
        case .delete: action = "delete"
        default: throw ComponentAdapterError.denied
        }
        let plan = try command.prepare(on:endpoint,path:path,action:action,headers:[:],profile:"mstodo")
        let url = try next.map { try endpoint.validate($0) } ?? endpoint.url(segments:path,query:query)
        var request = URLRequest(url:url)
        request.httpMethod = plan.method
        request.httpBody = plan.body
        request.allHTTPHeaderFields = plan.headers
        requests.append(request)
        guard !replies.isEmpty else { throw ServiceTransportError.connection }
        return replies.removeFirst()
    }
}

struct EcoE02bProtocolTests {
    private let subject = "00000000-1111-2222-3333-444444444444:account"
    private let generation = UUID()
    private let resource = "List-A=="
    private let record = EcoE02bMappingTests.record
    private var list: CJ {
        .object(["id":.string(resource),"displayName":.string("Lab"),"isShared":.bool(true),"isOwner":.bool(true)])
    }
    private func reply(_ value: CJ, status: Int = 200) throws -> ServiceResponse {
        .init(status:status,headers:["content-type":"application/json; charset=utf-8"],body:try JSONEncoder().encode(value))
    }
    private func scope(_ operation: String, _ input: [String:CJ] = [:], scopes: Set<String> = ["read","write"],
                       caller: String = "view", override: String? = nil) throws -> GraphTaskScope {
        var fields = input
        if operation != "lists" { fields["resource"] = .string(resource) }
        if operation == "tasks" { fields["filter"] = .string("all") }
        return try .init(operation:operation,caller:caller,selector:operation == "lists" ? nil : override ?? resource,
            settings:.object(["resources":.array([.string(resource)])]),input:.object(fields),scopes:scopes,
            subject:subject,generation:generation,account:"Lab account")
    }
    private func api(_ scope: GraphTaskScope, _ stub: TaskGraphPlayback) -> GraphTaskAPI {
        .init(scope:scope,now:.now) { try await stub.send($0,$1,$2,$3) }
    }
    private func version() throws -> String {
        try scope("tasks").version(.object(["id":.string(resource),"title":.string("Lab"),"owner":.bool(true),"shared":.bool(true)]))
    }
    private func observed(_ value: CJ) throws -> [String:CJ] {
        let task = try GraphTask(value)
        return ["id":.string(task.id),"version":.string(try task.version(version())),"previous":.string(task.title)]
    }
    private func record(_ changes: [String:CJ]) -> CJ {
        .object((record.objectValue ?? [:]).merging(changes) { _,new in new })
    }

    @Test func scopeBoundaries() throws {
        #expect(EcoE02b.routes.count == 8)
        for route in EcoE02b.routes {
            #expect(route.methods == ["oauth"])
            #expect(route.callers == ["view"])
            #expect(route.uses == [.display])
            #expect(route.requiresResource == (route.operation != "lists"))
            if route.action != "read" {
                #expect(throws:ComponentAdapterError.denied) { _ = try scope(route.operation,scopes:["read"]) }
            }
        }
        for caller in ["agent","widget","automation","script"] {
            #expect(throws:ComponentAdapterError.denied) { _ = try scope("tasks",caller:caller) }
        }
        #expect(throws:ComponentAdapterError.denied) { _ = try scope("tasks",override:"List-B") }
        #expect(throws:ComponentAdapterError.denied) { _ = try scope("edit",["priority":.string("urgent")]) }
        #expect(throws:ComponentAdapterError.denied) { _ = try scope("tasks",["link":.string("https://example.org")]) }
        let old = try version()
        let other = try GraphTaskScope(operation:"tasks",caller:"view",selector:resource,
            settings:.object(["resources":.array([.string(resource)])]),input:.object(["resource":.string(resource),"filter":.string("all")]),
            scopes:["read"],subject:subject + "2",generation:UUID(),account:"Lab account")
        #expect(try other.version(.object(["id":.string(resource),"title":.string("Lab"),"owner":.bool(true),"shared":.bool(true)])) != old)
    }

    @Test func listDiscoveryAndPagination() async throws {
        let next = "https://graph.microsoft.com/v1.0/me/todo/lists?$select=id,displayName,isShared,isOwner&$top=50&$skiptoken=page2"
        let other = CJ.object(["id":.string("List-B"),"displayName":.string("Lab"),"isShared":.bool(false),"isOwner":.bool(true)])
        let first = try reply(.object(["value":.array([list]),"@odata.nextLink":.string(next)]))
        let stub = try TaskGraphPlayback([first,reply(.object(["value":.array([list,other])]))])
        let result = try await api(scope("lists"),stub).read()
        #expect(result["items"]?.arrayValue?.map { $0["id"] } == [.string(resource),.string("List-B")])
        let reads = await stub.requests
        #expect(reads.count == 2)
        #expect(reads.last?.url?.absoluteString == next)
        for link in [next.replacingOccurrences(of:"graph.microsoft.com",with:"example.org"),
                     next.replacingOccurrences(of:"/me/",with:"/users/other/"),
                     next + "&$expand=tasks",next + "&$skip=5",next.replacingOccurrences(of:"$top=50",with:"$top=99")] {
            let bad = try TaskGraphPlayback([reply(.object(["value":.array([list]),"@odata.nextLink":.string(link)]))])
            await #expect(throws:ServiceTransportError.self) { _ = try await api(scope("lists"),bad).read() }
            #expect(await bad.requests.count == 1)
        }
        let loop = TaskGraphPlayback([first,first])
        await #expect(throws:ServiceTransportError.pagination) { _ = try await api(scope("lists"),loop).read() }
    }

    @Test func tasksAndChecklistAreListScoped() async throws {
        let stub = try TaskGraphPlayback([reply(list),reply(.object(["value":.array([record])]))])
        let rows = try await api(scope("tasks",scopes:["read"]),stub).read()
        #expect(rows["listVersion"] == .string(try version()))
        #expect(rows["canWrite"] == .bool(false))
        #expect(rows["items"]?.arrayValue?.first?["id"] == .string("Item1=="))
        let step = CJ.object(["id":.string("Step1"),"displayName":.string("Test lenses"),"isChecked":.bool(true)])
        let details = try TaskGraphPlayback([reply(list),reply(record),reply(.object(["value":.array([step])]))])
        let result = try await api(scope("checklist",observed(record)),details).read()
        #expect(result["items"]?.arrayValue?.first?["checked"] == .bool(true))
        let last = await details.requests.last
        #expect(last?.url?.path == "/v1.0/me/todo/lists/List-A==/tasks/Item1==/checklistItems")
        #expect(last?.httpMethod == "GET")
    }

    @Test func renameIsMinimalAndVerified() async throws {
        let changed = record(["title":.string("Read optics")])
        var input = try observed(record)
        input["title"] = .string("Read optics")
        let stub = try TaskGraphPlayback([reply(list),reply(record),reply(changed),reply(changed)])
        let result = try await api(scope("edit",input),stub).write()
        #expect(result["status"] == .string("verified"))
        let calls = await stub.requests
        #expect(calls.map(\.httpMethod) == ["GET","GET","PATCH","GET"])
        let body = try #require(calls[2].httpBody)
        let sent = try JSONDecoder().decode(CJ.self,from:body)
        #expect(sent == .object(["title":.string("Read optics")]))
        #expect(calls[2].url?.path == "/v1.0/me/todo/lists/List-A==/tasks/Item1==")
    }

    @Test func completionReopenAndIdenticalNextOccurrence() async throws {
        let complete = record(["status":.string("completed")])
        let reopened = record(["status":.string("notStarted")])
        let other = record(["id":.string("Item2==")])
        for (operation,before,after) in [("complete",record,complete),("reopen",complete,reopened)] {
            let stub = try TaskGraphPlayback([reply(list),reply(before),reply(after),reply(after)])
            let result = try await api(scope(operation,observed(before)),stub).write()
            #expect(result["id"] == .string("Item1=="))
            #expect(result["status"] == .string("verified"))
            let body = try #require(await stub.requests[2].httpBody)
            let sent = try JSONDecoder().decode(CJ.self,from:body)
            #expect(sent == .object(["status":after["status"] ?? .null]))
        }
        let wrong = try TaskGraphPlayback([reply(list),reply(record),reply(complete),reply(other)])
        await #expect(throws:ComponentAdapterError.unknown) {
            _ = try await api(scope("complete",observed(record)),wrong).write()
        }
        let subsequent = try TaskGraphPlayback([reply(list),reply(.object(["value":.array([complete,other])]))])
        let result = try await api(scope("tasks"),subsequent).read()
        #expect(result["items"]?.arrayValue?.count == 2)
    }

    @Test func createAndDeleteRequireConclusiveReadback() async throws {
        let create = try scope("create",["listVersion":.string(version()),"title":.string("Study optics")])
        let add = try TaskGraphPlayback([reply(list),reply(record,status:201),reply(record)])
        let created = try await api(create,add).write()
        #expect(created["status"] == .string("verified"))
        #expect(await add.requests.map(\.httpMethod) == ["GET","POST","GET"])
        let missing = try reply(.object(["error":.object(["code":.string("ErrorItemNotFound")])]),status:404)
        let removal = try scope("delete",observed(record))
        let ack = ServiceResponse(status:204,headers:[:],body:Data())
        let remove = try TaskGraphPlayback([reply(list),reply(record),ack,missing,reply(list)])
        let deleted = try await api(removal,remove).write()
        #expect(deleted["status"] == .string("deleted"))
        #expect(await remove.requests.map(\.httpMethod) == ["GET","GET","DELETE","GET","GET"])
        let lost = try TaskGraphPlayback([reply(list),reply(record),ack,missing,missing])
        await #expect(throws:ComponentAdapterError.unknown) { _ = try await api(removal,lost).write() }
    }

    @Test func conflictRefusalAndUncertainWriteNeverReplay() async throws {
        let action = try scope("complete",observed(record))
        let stale = try TaskGraphPlayback([reply(list),reply(record(["importance":.string("low")]))])
        await #expect(throws:ComponentAdapterError.conflict) { _ = try await api(action,stale).write() }
        #expect(await stale.requests.count == 2)
        let lost = try TaskGraphPlayback([reply(list),reply(record),reply(record(["status":.string("completed")]))])
        await #expect(throws:ComponentAdapterError.unknown) { _ = try await api(action,lost).write() }
        #expect(await lost.requests.map(\.httpMethod) == ["GET","GET","PATCH","GET"])
        for (status,error) in [(401,ComponentAdapterError.denied),(403,.denied),(429,.unavailable),(503,.unavailable),(500,.failed)] {
            let refused = try TaskGraphPlayback([reply(.object([:]),status:status)])
            await #expect(throws:error) { _ = try await api(action,refused).write() }
            #expect(await refused.requests.count == 1)
        }
        let wrong = try TaskGraphPlayback([reply(.object(["id":.string("List-B"),"displayName":.string("Lab"),
            "isShared":.bool(true),"isOwner":.bool(true)]))])
        await #expect(throws:ComponentAdapterError.denied) { _ = try await api(action,wrong).write() }
    }
}
