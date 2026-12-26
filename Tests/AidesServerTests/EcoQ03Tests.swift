#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// Isolated View workflow. Synthetic peers receive only the selected fields.
/// No signed service grants, live credentials, MCP or automatic cross-package calls.
struct EcoQ03Tests {
    private let steps = [("linear","blockers"),("zoom","create"),("todoist","create"),
                         ("airtable","update"),("dropbox","upload")]

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_Q03_PACKS"] != nil))
    func fiveArchivesOneWorkspace() async throws {
        let root = try #require(ProcessInfo.processInfo.environment["AIDES_TEST_Q03_PACKS"])
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let registry = ComponentRegistry(workspace:f.service.host.directory,testImports:true)
        let gateway = OperationGateway(registry:registry)
        func manage(_ body:[String:CJ], device:UUID) async throws -> CJ {
            var request = body
            request["revision"] = .int(await f.service.store.snapshot().contextRevision ?? 0)
            return try await gateway.manage(.object(request),device:device,service:f.service)
        }
        var keys = [String](), operations = [String:CJ]()
        for (profile,operation) in steps {
            let url = URL(filePath:root).appending(path:profile + "-1.0.0.zip")
            let bytes = try Data(contentsOf:url)
            let result = try await manage(["action":.string("install"),"zip":.string(bytes.base64EncodedString()),
                                           "hostCapabilities":HostCapability.advertisement], device:f.owner)
            let key = try result.field("installation")
            let state = await f.service.store.snapshot()
            let package = try #require(state.installed?[key])
            try registry.verifyContents(package)
            #expect(package.github == nil)
            #expect(package.manifest.id == profile)
            let connector = try #require(package.definitions?["connector/" + profile + ".json"])
            let op = try #require(connector["operations"]?.list.first { $0["id"] == .string(operation) })
            let route = try #require(ServiceHost.adapters.flatMap { $0.routes }.first {
                $0.profile == profile && $0.operation == operation
            })
            #expect(op["execution"]?["action"] == .string(route.action))
            #expect(Set(op["availability"]?.strings ?? []) == route.callers)
            #expect(route.callers.contains("view"))
            #expect(Set(op["input"]?["properties"]?.objectValue?.keys.map { $0 } ?? []) == route.inputs)
            #expect(ComponentInvocation.needsApproval(op,payload:.object(["readOnly":.bool(true)])) == (profile != "linear"))
            if profile == "dropbox" || profile == "zoom" {
                #expect(route.callers == ["view"])
                #expect(route.uses == [.display])
            }
            keys.append(key)
            operations[profile] = op
        }
        #expect(Set(keys).count == 5)
        try await flow(operations)
        for key in keys.reversed() {
            _ = try await manage(["action":.string("uninstall"),"installation":.string(key)],device:f.peer)
            #expect(await f.service.store.snapshot().installed?[key] == nil)
        }
    }

    // Always runs, even on hosts without the optional local ZIPs.
    @Test func refusalLostAcknowledgementAndWithdrawal() async throws { try await flow([:]) }

    private func flow(_ ops:[String:CJ]) async throws {
        let peer = Q03Peer()
        let linearInput = CJ.object(["resource":.string(Q03Peer.org + "/" + Q03Peer.team)])
        let scope = try LinearScope(subject:Q03Peer.org + "/" + Q03Peer.user,
            selector:linearInput.field("resource"),input:linearInput,writing:false)
        let linear = LinearAPI(scope:scope,input:linearInput) { try await peer.blockers($0) }
        let blocked = try await linear.issues(blockers:true)
        try contract(ops["linear"],linearInput,blocked)
        let key = try #require(blocked["items"]?.list.first?["key"]?.stringValue)
        #expect(key == "ENG-42")
        let start = try await schedule(key, peer, ops["zoom"])
        let action = try await followUp(key, start, peer, ops["todoist"])
        try await changeRecord(action, peer, ops["airtable"])
        // The user independently selects a local report. Service text, meeting
        // links and IDs are not included in its bytes.
        try await exportReport(peer, ops["dropbox"])
        #expect(await peer.mutations == ["zoom","todoist","airtable","dropbox"])
    }

    private func contract(_ op:CJ?, _ input:CJ, _ output:CJ? = nil) throws {
        guard let op else { return }
        try ComponentSchema.check(input, #require(op["input"]))
        if let output { try ComponentSchema.check(output, #require(op["output"]), strict:false) }
    }

    private func schedule(_ key:String, _ peer:Q03Peer, _ op:CJ?) async throws -> String {
        let form = CJ.object(["resource":.string("me"),"topic":.string("Discuss " + key),
            "start":.string("2030-01-10T11:00:00Z"),"zone":.string("UTC"),"minutes":.string("30")])
        let owner = try ZoomOwner("org:host")
        let now = try ZoomTime.parse("2029-01-01T00:00:00Z")
        let summary = try EcoN19.preview(form,owner:owner,op:"create",now:now)
        #expect(summary.contains("org / host") && summary.contains("Discuss ENG-42"))
        let api = ZoomAPI(owner:owner,input:form,now:now) { try await peer.zoom($0,$1,$2) }
        let result = try await api.execute("create")
        try contract(op,form,result)
        let row = try #require(result["items"]?.list.first)
        #expect(row["status"] == .string("created"))
        #expect(row["start_url"] == nil && row["password"] == nil && row["join_url"] == nil)
        return try row.field("start")
    }

    private func followUp(_ key:String, _ start:String, _ peer:Q03Peer, _ op:CJ?) async throws -> String {
        let generation = UUID(), settings = CJ.object(["resources":.array([.string("p3")])])
        func api(_ name:String, _ input:CJ, _ grants:Set<String>) throws -> TodoistAPI {
            let scope = try TodoistScope(operation:name,input:input,caller:"view",selector:"p3",settings:settings,
                subject:"author",generation:generation,scopes:grants)
            return TodoistAPI(scope:scope,now:.distantPast) { try await peer.todoist($0,$1,$2) }
        }
        let list = try api("tasks",.object(["resource":.string("p3")]),["read"])
        let project = try await list.read()
        let due = try ZoomTime.parse(start).addingTimeInterval(3600).ISO8601Format()
        let draft = CJ.object(["resource":.string("p3"),"title":.string("Follow up " + key),
            "projectVersion":.string(try project.field("projectVersion")),"schedule":.string("time"),"due":.string(due)])
        try contract(op,draft)
        // In-memory only. The user declines the extra add scope on the first attempt.
        #expect(throws:ComponentAdapterError.denied) { try api("create",draft,["read"]) }
        #expect(await peer.mutations == ["zoom"])
        let create = try api("create",draft,["read","add"])
        #expect(create.input == draft)
        let result = try await create.write()
        try contract(op,draft,result)
        #expect(result["status"] == .string("verified"))
        let row = try #require(result["items"]?.list.first)
        #expect(row["due"] == .string("2030-01-10T12:00:00Z"))
        return try row.field("title")
    }

    private func changeRecord(_ title:String, _ peer:Q03Peer, _ op:CJ?) async throws {
        let resource = "app11111111111111/tbl22222222222222/viw33333333333333/fld44444444444444"
        let generation = UUID()
        func api(_ input:CJ, write:Bool) throws -> AirtableAPI {
            let scope = try AirtableScope(resource,input:input,writing:write)
            return AirtableAPI(scope:scope,generation:generation,input:input) { try await peer.airtable($0,$1,$2) }
        }
        let reader = try api(.object(["resource":.string(resource)]),write:false)
        let grid = try await reader.read("records")
        let old = try #require(grid["items"]?.list.first)
        let draft = CJ.object(["resource":.string(resource),"id":.string(try old.field("id")),
            "schema":.string(try grid.field("schema")),"version":.string(try old.field("version")),
            "before":.string(try old.field("cells")),"field":.string("fld44444444444444"),
            "value":.string(title),"clear":.bool(false)])
        try contract(op,draft)
        let editor = try api(draft,write:true)
        await #expect(throws:ComponentAdapterError.unknown) { try await editor.write(create:false) }
        #expect(await peer.mutations == ["zoom","todoist","airtable"])
        // Reconcile by authorized record ID instead of submitting the PATCH again.
        let fresh = try await reader.read("records")
        let current = try #require(fresh["items"]?.list.first)
        #expect(current["id"] == old["id"] && current["version"] != old["version"])
        #expect(current["title"] == draft["value"])
        #expect(current["cells"]?.text.contains(title) == true)
    }

    private func exportReport(_ peer:Q03Peer, _ op:CJ?) async throws {
        let root = try DropboxRoot("dbid:alpha/88/id:team",subject:"dbid:alpha")
        let client = DropboxAPI(root:root,scope:"isolated") { command,path,_,_ in
            try await peer.dropbox(command,path)
        }
        let grant = DataPurposeGrant(source:"isolated",expiresAt:.distantFuture,platform:[.display],
            user:[.display],resource:[.display],selection:[.display],sensitivity:[.display])
        #expect(throws:ComponentAdapterError.denied) {
            try EcoN09.requirePurposes(grant.restricted(to:[]),for:"upload")
        }
        #expect(await peer.dropboxCalls == 0)
        try EcoN09.requirePurposes(grant,for:"upload")
        try await client.verify()
        let folder = try await client.resolve("")
        let bytes = Data("Weekly report\n".utf8)
        let form = CJ.object(["resource":.string(root.selector),"folder":.string(""),
            "folderVersion":.string(folder.version),"name":.string("Report.txt"),
            "digest":.string(ComponentAdapterHost.digest(bytes)),"handle":.string(String(repeating:"a",count:64))])
        try contract(op,form)
        let result = try await client.upload(bytes,name:form.field("name"),parent:folder,path:"")
        #expect(result.rev == "123456789a")
        #expect(await peer.downloads == 1)
    }
}

private actor Q03Peer {
    static let org = "10000000-0000-4000-8000-000000000001"
    static let team = "20000000-0000-4000-8000-000000000002"
    static let user = "30000000-0000-4000-8000-000000000003"
    var mutations = [String]()
    var dropboxCalls = 0
    var downloads = 0
    private var cell = "Pending"

    private func json(_ text:String) throws -> CJ {
        try ComponentJSONDocument.decode(Data(text.utf8),path:"Q03")
    }
    private func response(_ text:String, _ status:Int = 200) -> ServiceResponse {
        ServiceResponse(status:status,headers:["content-type":"application/json"],body:Data(text.utf8))
    }

    func blockers(_ command:ServiceCommand) throws -> CJ {
        let endpoint = try ServiceEndpoint(official:"https://api.linear.app")
        let request = try command.prepare(on:endpoint,path:["graphql"],action:"read",headers:[:],profile:"linear")
        #expect(!request.mutating && request.method == "POST")
        let payload = try ComponentJSONDocument.decode(#require(request.body),path:"request")
        #expect(payload["variables"]?["team"] == .string(Self.team))
        let filter = try #require(payload["variables"]?["filter"])
        #expect(filter["hasBlockedByRelations"]?["eq"] == .bool(true))
        #expect(filter["cycle"]?["isActive"]?["eq"] == .bool(true))
        return try EcoN07.data(response("""
        {"data":{"viewer":{"id":"\(Self.user)","active":true,"app":false,"organization":{"id":"\(Self.org)"}},
        "team":{"id":"\(Self.team)","organization":{"id":"\(Self.org)","name":"Demo"},"name":"Engineering",
        "archivedAt":null,"issues":{"pageInfo":{"hasNextPage":false},"nodes":[{
        "id":"40000000-0000-4000-8000-000000000004","identifier":"ENG-42","title":"Internal details",
        "url":"https://linear.app/demo/issue/ENG-42","team":{"id":"\(Self.team)"},"archivedAt":null,
        "trashed":false,"priority":1,"state":{"id":"50000000-0000-4000-8000-000000000005","name":"Open"},
        "assignee":null,"project":null,"cycle":null,"labelIds":[],"updatedAt":"2029-01-01T10:00:00Z"}]}}}}
        """))
    }

    func zoom(_ command:ServiceCommand, _ path:[String], _ query:[URLQueryItem]) throws -> ServiceResponse {
        #expect(query.isEmpty)
        let meeting = """
        {"id":123456789,"topic":"Discuss ENG-42","host_id":"host","type":2,"timezone":"UTC",
        "duration":30,"start_time":"2030-01-10T11:00:00Z","uuid":"opaque","password":"hidden",
        "start_url":"https://example.invalid/host","join_url":"https://example.invalid/join"}
        """
        switch (command,path.joined(separator:"/")) {
        case (.get,"users/me"): return response(#"{"id":"host","account_id":"org","status":"active"}"#)
        case (.post(let body),"users/me/meetings"):
            let expected = try json("""
            {"topic":"Discuss ENG-42","type":2,"start_time":"2030-01-10T11:00:00Z","timezone":"UTC",
            "duration":30,"settings":{"waiting_room":true,"join_before_host":false,"use_pmi":false}}
            """)
            #expect(body == expected)
            mutations.append("zoom")
            return response(meeting,201)
        case (.get,"meetings/123456789"):
            #expect(mutations == ["zoom"])
            return response(meeting)
        default: throw ComponentAdapterError.invalid
        }
    }

    func todoist(_ path:[String], _ query:[URLQueryItem], _ body:CJ?) throws -> CJ {
        let fixture = """
        {"id":"todo1","project_id":"p3","content":"Follow up ENG-42","checked":false,"is_deleted":false,
         "updated_at":"2029-01-01T15:00:00Z","priority":1,"labels":[],
         "due":{"date":"2030-01-10T12:00:00Z","is_recurring":false}}
        """
        if let body {
            #expect(path == ["tasks"] && query.isEmpty)
            #expect(try body == json(#"{"project_id":"p3","content":"Follow up ENG-42","due_datetime":"2030-01-10T12:00:00Z"}"#))
            mutations.append("todoist")
            return try json(fixture)
        }
        switch path.joined(separator:"/") {
        case "user": return try json(#"{"id":"author","tz_info":{"timezone":"UTC"}}"#)
        case "projects/p3": return try json("""
            {"id":"p3","name":"Team","role":"READ_WRITE","is_deleted":false,"is_frozen":false,"is_archived":false}
            """)
        case "tasks":
            #expect(query.contains(.init(name:"project_id",value:"p3")))
            return try json(#"{"results":[],"next_cursor":null}"#)
        case "tasks/todo1":
            #expect(mutations == ["zoom","todoist"])
            return try json(fixture)
        default: throw ComponentAdapterError.invalid
        }
    }

    func airtable(_ command:ServiceCommand, _ path:[String], _ query:[URLQueryItem]) throws -> CJ {
        switch path.joined(separator:"/") {
        case "meta/bases": return try json(#"{"bases":[{"id":"app11111111111111","permissionLevel":"edit"}]}"#)
        case "meta/bases/app11111111111111/tables":
            return try json("""
            {"tables":[{"id":"tbl22222222222222","name":"Team",
            "views":[{"id":"viw33333333333333","name":"Open","type":"grid","visibleFieldIds":["fld44444444444444"]}],
            "fields":[{"id":"fld44444444444444","name":"Action","type":"singleLineText"}]}]}
            """)
        case "app11111111111111/tbl22222222222222":
            if case .patch(let body) = command {
                let expected = try json("""
                {"records":[{"id":"rec55555555555555","fields":{"fld44444444444444":"Follow up ENG-42"}}],
                 "typecast":false,"returnFieldsByFieldId":true}
                """)
                #expect(body == expected)
                cell = "Follow up ENG-42"
                mutations.append("airtable")
                throw ComponentAdapterError.unknown
            }
            guard case .get = command else { throw ComponentAdapterError.invalid }
            #expect(query.contains(.init(name:"view",value:"viw33333333333333")))
            #expect(query.contains(.init(name:"fields[]",value:"fld44444444444444")))
            return .object(["records":.array([.object(["id":.string("rec55555555555555"),
                "fields":.object(["fld44444444444444":.string(cell)])])])])
        default: throw ComponentAdapterError.invalid
        }
    }

    func dropbox(_ command:ServiceCommand, _ path:[String]) throws -> ServiceResponse {
        dropboxCalls += 1
        let bytes = Data("Weekly report\n".utf8)
        let hash = DropboxAPI.contentHash(bytes)
        let metadata = """
        {".tag":"file","id":"id:file","name":"Report.txt","rev":"123456789a",
        "path_lower":"/team/report.txt","path_display":"/Team/Report.txt","content_hash":"\(hash)",
        "size":14,"is_downloadable":true,"server_modified":"2030-01-10T13:00:00Z"}
        """
        switch (command,path.joined(separator:"/")) {
        case (.query(.null),"2/users/get_current_account"):
            return response(#"{"account_id":"dbid:alpha","root_info":{"home_namespace_id":"88"}}"#)
        case (.query(let args),"2/files/get_metadata"):
            switch args["path"]?.text {
            case "id:team": return response("""
                {".tag":"folder","id":"id:team","name":"Team","path_lower":"/team","path_display":"/Team"}
                """)
            case "/Team/Report.txt": return response(#"{"error":{".tag":"path","path":{".tag":"not_found"}}}"#,409)
            case "id:file": return response(metadata)
            default: throw ComponentAdapterError.invalid
            }
        case (.dropboxUpload(let args,let data),"2/files/upload"):
            #expect(data == bytes && args["path"] == .string("/Team/Report.txt"))
            #expect(args["mode"] == .string("add") && args["strict_conflict"] == .bool(true))
            mutations.append("dropbox")
            return response(metadata)
        case (.dropboxDownload(let args),"2/files/download"):
            #expect(args["path"] == .string("rev:123456789a"))
            downloads += 1
            return ServiceResponse(status:200,headers:["dropbox-api-result":metadata],body:bytes)
        default: throw ComponentAdapterError.invalid
        }
    }
}
#endif
