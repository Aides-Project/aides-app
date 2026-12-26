import AidesCore
import Foundation
import Testing
@testable import AidesServer

actor JiraReplay {
    typealias F = JiraFixture
    enum Mode { case normal, withdrawn, changed, denied, moved, unknown, lost, stale }
    let mode: Mode
    var writes = 0
    var change = [String:CJ]()
    var comment = CJ.null
    init(_ mode: Mode = .normal) { self.mode = mode }

    func fetch(_ command: ServiceCommand, _ path: [String], _ query: [String:String]) throws -> CJ {
        switch command {
        case .get: break
        case .post(let body):
            writes += 1
            if path == ["issue"] {
                #expect(body["fields"]?["project"]?["id"] == .string("10"))
                #expect(body["fields"]?["issuetype"]?["id"] == .string("1"))
                #expect(body["fields"]?["summary"] == .string("Review"))
                return .object(["id":.string("100"),"key":.string("TEST-100")])
            }
            if path == ["issue","100","comment"] {
                comment = body["body"] ?? .null
                return .object(["id":.string("90")])
            }
            #expect(path == ["issue","100","transitions"])
            #expect(body["transition"]?["id"] == .string("3"))
            #expect(body["fields"]?["resolution"]?["id"] == .string("4"))
            if mode != .unknown { change["status"] = .object(["id":.string("2"),"name":.string("Done")]) }
            if mode == .lost { throw ComponentAdapterError.unknown }
            return .null
        case .replace(let body):
            writes += 1
            #expect(path == ["issue","100"])
            if let due = body["fields"]?["duedate"] { change["duedate"] = due }
            if let member = body["fields"]?["assignee"]?["accountId"] {
                change["assignee"] = .object(["accountId":member,"displayName":.string("Jordan")])
            }
            return .null
        default: throw ComponentAdapterError.invalid
        }

        switch path {
        case ["mypermissions"]:
            let names = (query["permissions"] ?? "").components(separatedBy:",")
            let permissions = names.map { ($0,CJ.object(["havePermission":.bool(mode != .denied)])) }
            return .object(["permissions":.object(Dictionary(uniqueKeysWithValues:permissions))])
        case ["search","jql"]: return F.search(F.issue())
        case ["issue","100"]:
            if mode == .moved { return F.issue(["project":.object(["id":.string("20")])]) }
            if mode == .stale { return F.issue(["summary":.string("Changed")]) }
            return F.issue(change)
        case ["issue","100","transitions"]:
            #expect(query["expand"] == "transitions.fields")
            let choices = mode == .changed ? ["5"] : ["4"]
            let field = F.field("resolution",type:"resolution",choices:choices)
            let option = CJ.object(["id":.string("3"),"name":.string("Resolve"),
                "to":.object(["id":.string("2"),"name":.string("Done")]),"fields":.object(["resolution":field])])
            return .object(["transitions":.array(mode == .withdrawn ? [] : [option])])
        case ["issue","createmeta","10","issuetypes"]:
            return .object(["startAt":.int(0),"total":.int(1),"issueTypes":.array([
                .object(["id":.string("1"),"name":.string("Bug"),"subtask":.bool(false)])])])
        case ["issue","createmeta","10","issuetypes","1"]:
            return .object(["startAt":.int(0),"total":.int(2),"fields":.array([
                F.field("summary"),F.field("description")])])
        case ["issue","100","comment","90"]:
            return .object(["id":.string("90"),"body":comment,"author":.object(["accountId":.string(F.subject)])])
        case ["issue","100","comment"]:
            return .object(["total":.int(1),"startAt":.int(0),
                            "comments":.array([.object(["id":.string("90"),"body":comment])])])
        case ["issue","100","editmeta"]:
            return .object(["fields":.object(["duedate":F.field("duedate",required:false),
                                              "assignee":F.field("assignee")])])
        case ["user","assignable","search"]:
            #expect(query["issueId"] == "100")
            return .array([.object(["accountId":.string("711:writer"),"active":.bool(true),
                                    "emailAddress":.string("private"),"displayName":.string("Jordan")])])
        default: throw ComponentAdapterError.invalid
        }
    }

    nonisolated func api(_ op: String, _ inputs: [String:String]) throws -> JiraAPI {
        let scope = try F.scope(op,inputs)
        let endpoint = try ServiceEndpoint(official:JiraScope.origin)
        return JiraAPI(scope:scope,now:.now) { command,path,query in
            let target = try endpoint.url(segments:path,query:query)
            let plan = try command.prepare(on:endpoint,path:path,action:scope.route.action,headers:[:],profile:"jira")
            #expect(target.host == "api.atlassian.com" && target.scheme == "https")
            #expect(target.path == "/" + path.joined(separator:"/"))
            #expect(plan.mutating == (plan.method != "GET"))
            let payload: CJ
            if path == ["me"] { payload = F.account }
            else if path == ["oauth","token","accessible-resources"] { payload = F.access }
            else if path == scope.base + ["project","10"] { payload = F.project }
            else {
                guard path.starts(with:scope.base) else { throw ComponentAdapterError.denied }
                let params = Dictionary(uniqueKeysWithValues:query.map { ($0.name,$0.value ?? "") })
                let request: ServiceCommand
                if let body = plan.body {
                    let decoded = try ComponentJSONDocument.decode(body,path:"jira-request")
                    request = plan.method == "POST" ? .post(decoded) : .replace(decoded)
                } else { request = .get }
                payload = try await self.fetch(request,Array(path.dropFirst(scope.base.count)),params)
            }
            let status = !plan.mutating ? 200 : payload == .null ? 204 : 201
            let bytes = status == 204 ? Data() : try JSONEncoder().encode(payload)
            let reply = ServiceResponse(status:status,headers:["content-type":"application/json"],body:bytes)
            let expected = !plan.mutating ? 200 : ["create","comment"].contains(op) ? 201 : 204
            return try GroupS03c.decode(reply,expected:expected)
        }
    }
}

struct GroupS03cWorkflowTests {
    func base(_ replay: JiraReplay) async throws -> [String:String] {
        let result = try await replay.api("detail",["id":"100"]).read()
        let version = try #require(result["items"]?.list.first?["version"]?.stringValue)
        return ["id":"100","version":version,"previous":"Review"]
    }
    func transition(_ replay: JiraReplay) async throws -> [String:String] {
        var fields = try await base(replay)
        let choices = try await replay.api("transitions",["id":"100"]).read()
        #expect(choices["items"]?.list.first?["title"] == .string("Resolve"))
        let screen = try await replay.api("form",["id":"100","transition":"3"]).read()
        #expect(screen["items"]?.list.first?["required"] == .bool(true))
        fields["formVersion"] = try #require(screen["formVersion"]?.stringValue)
        fields.merge(["transition":"3","transitionName":"Resolve","from":"Open","to":"Done","values":"resolution=4"]) { $1 }
        return fields
    }

    @Test func realTransitionAndReconciliation() async throws {
        let replay = JiraReplay()
        let values = try await transition(replay)
        let api = try replay.api("transition",values)
        let receipt = try await api.write()
        #expect(receipt["verified"] == .bool(true))
        #expect(receipt["items"]?.list.first?["state"] == .string("Done"))
        await #expect(throws:ComponentAdapterError.conflict) { try await api.write() }
        #expect(await replay.writes == 1)
    }

    @Test func failClosedBeforeWrite() async throws {
        let fields = try await transition(JiraReplay())
        for (mode,error) in [(JiraReplay.Mode.withdrawn,ComponentAdapterError.conflict),(.changed,.conflict),
                             (.denied,.denied),(.moved,.denied),(.stale,.conflict)] {
            let replay = JiraReplay(mode)
            let api = try replay.api("transition",fields)
            await #expect(throws:error) { try await api.write() }
            #expect(await replay.writes == 0)
        }
        let replay = JiraReplay()
        var incomplete = fields
        incomplete["values"] = nil
        let api = try replay.api("transition",incomplete)
        await #expect(throws:ComponentAdapterError.invalid) { try await api.write() }
        #expect(await replay.writes == 0)
    }

    @Test func noRetryOnUnknownOrMissingReceipt() async throws {
        for mode in [JiraReplay.Mode.lost,.unknown] {
            let replay = JiraReplay(mode)
            let api = try await replay.api("transition",transition(replay))
            await #expect(throws:ComponentAdapterError.unknown) { try await api.write() }
            let read = try await replay.api("detail",["id":"100"]).read()
            #expect(read["items"]?.list.first?["state"] == .string(mode == .lost ? "Done" : "Open"))
            #expect(await replay.writes == 1)
        }
    }

    @Test func createAndCheckType() async throws {
        let replay = JiraReplay()
        let result = try await replay.api("fields",["type":"1"]).read()
        let version = try #require(result["formVersion"]?.stringValue)
        let fields = ["type":"1","typeName":"Bug","title":"Review","formVersion":version,"values":"description=Steps"]
        let receipt = try await replay.api("create",fields).write()
        #expect(receipt["items"]?.list.first?["key"] == .string("TEST-100"))
        #expect(receipt["verified"] == .bool(true))
        #expect(await replay.writes == 1)
    }

    @Test func rejectChangedAssigneeAndWrongType() async throws {
        let replay = JiraReplay()
        let candidates = try await replay.api("members",["id":"100","query":"Jor"]).read()
        #expect(candidates["items"]?.list.first == .object(["id":.string("711:writer"),"title":.string("Jordan")]))
        var data = try await base(replay)
        data["member"] = "711:writer"
        data["memberName"] = "Renamed"
        let assign = try replay.api("assign",data)
        await #expect(throws:ComponentAdapterError.denied) { try await assign.write() }
        let types = try await replay.api("types",[:]).read()
        #expect(types["items"]?.list.first?["title"] == .string("Bug"))
        let wrong = try replay.api("create",["type":"1","typeName":"Task","title":"Review",
                                              "formVersion":String(repeating:"a",count:64)])
        await #expect(throws:ComponentAdapterError.conflict) { try await wrong.write() }
        #expect(await replay.writes == 0)
    }

    @Test func commentAndEditReceipts() async throws {
        let replay = JiraReplay()
        let changes = [("due",["due":"clear"]),("assign",["member":"711:writer","memberName":"Jordan"]),
                       ("comment",["message":"Reviewed\nThanks"])]
        for (op,values) in changes {
            var fields = try await base(replay)
            fields.merge(values) { $1 }
            let receipt = try await replay.api(op,fields).write()
            #expect(receipt["verified"] == .bool(true))
        }
        #expect(await replay.writes == 3)
        let comments = try await replay.api("comments",["id":"100"]).read()
        #expect(comments["items"]?.list.first?["title"] == .string("Reviewed\nThanks"))
    }
}
