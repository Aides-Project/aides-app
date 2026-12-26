import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct OAuthTableTests {
    private func fixture(_ name: String) throws -> CJ {
        let root = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"Fixtures/OAuthService/v2")
        return try JSONDecoder().decode(CJ.self,from:Data(contentsOf:root.appending(path:name+".json")))
    }

    private func json(_ text: String) throws -> CJ {
        try ComponentJSONDocument.decode(Data(text.utf8),path:"test")
    }

    private func profile(_ id: String = "todoist") throws -> OAuthServiceProfile {
        // Public API paths, isolated loopback identity and test-only provenance.
        var row = try #require(fixture("payload")["profiles"]?.list.first?.objectValue)
        for key in ["id","entry","declaration","component"] { row[key] = .string(id) }
        row["repository"] = .string("Aides-Project/comp-" + id)
        row["callbackPath"] = .string("/oauth/" + id)
        row["refreshPolicy"] = .string("rotate")
        if id == "todoist" {
            row["apiRoot"] = .string("/api/v1")
            row["identityPath"] = .string("/api/v1/user")
            row["scopes"] = try json(#"{"read":"data:read","add":"task:add"}"#)
            row["actions"] = try .array([
                json(#"""
                {"operation":"tasks","action":"read","method":"GET","path":"/api/v1/tasks",
                 "parameters":{"project_id":"query","cursor":"query","limit":"query"},
                 "pagination":{"cursor":"cursor","next":"next_cursor","limit":"limit","maximum":2},
                 "result":"results","fields":["id","content"],"maxBytes":1024,"scopes":["read"],
                 "callers":["view"],"uses":["display"]}
                """#),
                json(#"""
                {"operation":"create","action":"create","method":"POST","path":"/api/v1/tasks",
                 "parameters":{"project_id":"body","content":"body"},"pagination":null,
                 "result":null,"fields":["id","content"],"maxBytes":1024,"scopes":["read","add"],
                 "callers":["view"],"uses":["display"]}
                """#)])
        } else {
            row["apiRoot"] = .string("/v0")
            row["identityPath"] = .string("/v0/meta/whoami")
            row["scopes"] = try json(#"{"read":"data.records:read"}"#)
            row["actions"] = try .array([json(#"""
                {"operation":"record","action":"read","method":"GET","path":"/v0/appABC/tblABC/{id}",
                 "parameters":{"id":"path"},"pagination":null,"result":null,"fields":["id","createdTime"],
                 "maxBytes":1024,"scopes":["read"],"callers":["view"],"uses":["display"]}
                """#)])
        }
        return try OAuthServiceProfile(.object(row))
    }

    private func operation(_ name: String) throws -> CJ {
        let id = name == "record" ? "airtable" : "todoist"
        let string: CJ = .object(["type":.string("string")])
        func object(_ fields:[String:CJ], _ required:[String]) -> CJ {
            .object(["type":.string("object"),"properties":.object(fields),
                     "required":.array(required.map(CJ.string)),"additionalProperties":.bool(false)])
        }
        let action = name == "create" ? "create" : "read"
        let row = object(["id":string,"content":string],["id","content"])
        let input, output: CJ
        switch name {
        case "record":
            input = object(["id":string],["id"])
            output = object(["id":string,"createdTime":string],["id","createdTime"])
        case "create":
            input = object(["project_id":string,"content":string],["project_id","content"])
            output = row
        default:
            input = object(["project_id":string,"limit":.object(["type":.string("integer")]),"cursor":string],["project_id"])
            output = object(["results":.object(["type":.string("array"),"items":row]),"next_cursor":string],["results"])
        }
        return .object(["id":.string(name),"input":input,"output":output,"connection":.string(id),
            "resources":.array([.string("service")]),"availability":.array([.string("view")]),
            "effects":.array([.string(action),.string("outbound")]),
            "execution":.object(["adapter":.string("host"),"version":.int(1),"capability":.string("service"),
                "action":.string(action),"profile":.object(["id":.string("oauth.v2." + id)])])])
    }

    @Test func scopesSchemaAndPathConfinement() throws {
        let tasks = try profile(), create = try operation("create"), list = try operation("tasks")
        #expect(tasks.permits(["read"],for:list))
        #expect(!tasks.permits(["read"],for:create))
        #expect(!tasks.permits(["add"],for:create))
        #expect(tasks.permits(["read","add"],for:create))
        #expect(!tasks.permits(["read","add","other"],for:list))
        #expect(!HostContract.permits(create,"widget"))
        for extra in ["url","path","headers","scope","resource","token","other"] {
            #expect(throws:(any Error).self) {
                try OAuthTableRequest(profile:tasks,operation:list,input:.object(["project_id":.string("p"),extra:.string("x")]))
            }
        }
        for page in [#"{"project_id":"p","cursor":"https://evil.test"}"#,
                     #"{"project_id":"p","limit":3}"#, #"{"project_id":"p","limit":0}"#] {
            #expect(throws:(any Error).self) { try OAuthTableRequest(profile:tasks,operation:list,input:json(page)) }
        }
        let table = try profile("airtable"), record = try operation("record")
        #expect(!table.permits(["read"],for:list))
        for key in ["","..","a/b","%2e%2e","a?b=c","a#b","id;extra","a\\b","https://evil.test","@other"] {
            #expect(throws:(any Error).self) {
                try OAuthTableRequest(profile:table,operation:record,input:.object(["id":.string(key)]))
            }
        }
    }

    @Test func injectedPageSizeRespectsNarrowerConnector() throws {
        let tasks = try profile()
        var list = try #require(operation("tasks").objectValue)
        list["input"] = try json(#"""
            {"type":"object","properties":{"project_id":{"type":"string"},"cursor":{"type":"string"},
             "limit":{"type":"integer","maximum":1}},"required":["project_id"],"additionalProperties":false}
            """#)
        let page = try OAuthTableRequest(profile:tasks,operation:.object(list),input:json(#"{"project_id":"p01"}"#))
        #expect(page.url.absoluteString == "https://api.example.com/api/v1/tasks?limit=1&project_id=p01")
    }

    @Test func malformedOrSensitivePagesDeliverNothing() throws {
        let query = try OAuthTableRequest(profile:profile(),operation:operation("tasks"),
                                          input:json(#"{"project_id":"p","cursor":"old","limit":1}"#))
        let secret = try HostAccountSecret(access:"access-sample",refresh:"refresh-sample")
        for example in [#"{"results":[],"next_cursor":"old"}"#, #"{"results":[],"next_cursor":"refresh-sample"}"#,
                        #"{"results":[],"next_cursor":"https://evil.test"}"#, #"{"results":[],"results":[]}"#,
                        #"{"results":[{"id":"a","content":"access-sample"}]}"#, #"{"results":[{"id":"a"}]}"#,
                        #"{"results":[{"id":"a","content":"X"},{"id":"b","content":"Y"}]}"#,
                        #"{"results":[],"error":"partial"}"#, #"{"results":[],"errors":[{}]}"#,
                        String(repeating:" ",count:1025)] {
            let response = ServiceResponse(status:200,headers:["content-type":"application/json"],body:Data(example.utf8))
            #expect(throws:(any Error).self) { try query.project(response,secret:secret) }
        }
        for status in [202,207,401,403,409,429,503] {
            let response = ServiceResponse(status:status,headers:["content-type":"application/json"],
                                           body:Data(#"{"results":[]}"#.utf8))
            #expect(throws:(any Error).self) { try query.project(response,secret:secret) }
        }
    }

    @Test func signedMigrationCannotRevertOrResurrect() async throws {
        let f = try await ComponentUpdateTests.Fixture()
        defer { f.dispose() }
        let store = f.service.store
        let state = await store.snapshot()
        let workspace = try #require(state.workspaceID)
        let signer = OAuthDeliveryTests.Signer()
        let payload = try fixture("payload")
        let clock = ISO8601DateFormatter()
        func snapshot(_ revision:Int, status:String = "active") throws -> Data {
            var row = try #require(payload["profiles"]?.list.first?.objectValue)
            row["revision"] = .int(revision)
            row["status"] = .string(status)
            return try signer.sign(["kind":.string("aides.oauth"),"schemaVersion":.int(2),"revision":.int(revision),
                "issuedAt":.string(clock.string(from:.now)),"expiresAt":.string(clock.string(from:.now.addingTimeInterval(600))),
                "profiles":.array([.object(row)])])
        }
        func accept(_ document:Data) async throws {
            try await store.acceptOAuthSnapshot(document,keys:signer.keys,workspace:workspace)
        }
        try await accept(signer.document(1))
        try await accept(snapshot(2))
        #expect(state.oauthEpoch("demo") == 2)
        await #expect(throws:StorageError.self) { try await accept(signer.document(3)) }
        try await accept(snapshot(3,status:"withdrawn"))
        #expect(state.oauthIdentity("demo") == nil)
        #expect(state.oauthReservedIDs.contains("demo"))
        try await accept(snapshot(4))
        #expect(state.oauthEpoch("demo") == 4)
    }

    #if DEBUG
    @Test func twoProvidersThroughTLSAndNoMutationReplay() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        let server = Process(), pipe = Pipe()
        let script = URL(filePath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"Fixtures/Transport/loopback.py")
        server.executableURL = URL(filePath:"/usr/bin/python3")
        server.arguments = ["-I",script.path,"oauth-table"]
        server.currentDirectoryURL = root
        server.standardOutput = pipe
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { stopLoopbackServer(server) }
        let port = try #require(Int(String(decoding:pipe.fileHandleForReading.availableData,as:UTF8.self)
            .trimmingCharacters(in:.whitespacesAndNewlines)))
        let transport = ServiceTransport(loopbackTestAnchor:try Data(contentsOf:root.appending(path:"ca.der")),port:port)
        let secret = try HostAccountSecret(access:"access-sample",refresh:"refresh-sample")
        func invoke(_ name:String, _ input:String) async throws -> CJ {
            let call = try OAuthTableRequest(profile:profile(name == "record" ? "airtable" : "todoist"),
                                             operation:operation(name),input:json(input))
            return try await call.perform(transport:transport,secret:secret,recheck:{})
        }
        let first = try await invoke("tasks",#"{"project_id":"p01"}"#)
        let firstExpected = try json(#"{"results":[{"id":"t1","content":"Alpha"}],"next_cursor":"a+b/z=="}"#)
        #expect(first == firstExpected)
        let second = try await invoke("tasks",#"{"project_id":"p01","cursor":"a+b/z=="}"#)
        let secondExpected = try json(#"{"results":[{"id":"t2","content":"Beta"}]}"#)
        #expect(second == secondExpected)
        let record = try await invoke("record",#"{"id":"recABC"}"#)
        let recordExpected = try json(#"{"id":"recABC","createdTime":"2026-02-01T00:00:00Z"}"#)
        #expect(record == recordExpected)
        let created = try await invoke("create",#"{"project_id":"p01","content":"Gamma"}"#)
        let createdExpected = try json(#"{"id":"t3","content":"Gamma"}"#)
        #expect(created == createdExpected)
        for content in ["lost","pending"] {
            await #expect(throws:ComponentAdapterError.unknown) {
                try await invoke("create",#"{"project_id":"p01","content":"\#(content)"}"#)
            }
        }
        let denied = try OAuthTableRequest(profile:profile(),operation:operation("create"),
                                           input:json(#"{"project_id":"p01","content":"Gamma"}"#))
        await #expect(throws:ComponentAdapterError.denied) {
            try await denied.perform(transport:transport,secret:secret) { throw ComponentAdapterError.denied }
        }
        #expect(try Data(contentsOf:root.appending(path:"writes")).count == 3)
    }
    #endif
}

extension OAuthTableTests {
    @Test func nativeDriverPinsAndStrictBooleanParsing() throws {
        var payload = try #require(fixture("payload").objectValue)
        var row = try #require(payload["profiles"]?.list.first?.objectValue)
        for key in ["id","entry","declaration","component"] { row[key] = .string("linear") }
        row["repository"] = .string("Aides-Project/comp-linear")
        row["callbackPath"] = .string("/oauth/linear")
        row["native"] = .bool(true)
        row["issuer"] = .string("https://linear.app")
        row["origin"] = .string("https://api.linear.app")
        row["authorizationURL"] = .string("https://linear.app/oauth/authorize")
        row["tokenURL"] = .string("https://api.linear.app/oauth/token")
        row["revocationURL"] = .string("https://api.linear.app/oauth/revoke")
        row["identityPath"] = .string("/graphql")
        row["apiRoot"] = .string("/graphql")
        row["refreshPolicy"] = .string("rotate")
        row["scopes"] = .object(["read":.string("read")])
        row["actions"] = try .array([json(#"""
            {"operation":"issues","action":"read","scopes":["read"],"callers":["view"],"uses":["display"]}
            """#)])
        payload["profiles"] = .array([.object(row)])
        let bytes = try JSONEncoder().encode(payload)
        let trusted = try OAuthServiceSnapshot(payload:bytes)
        let service = try #require(trusted.profiles.first)
        try service.validateNativeRegistration()
        #expect(service.callbackIssuer == nil)
        #expect(service.scopeSeparator == ",")
        #expect(service.actions.first?.http == nil)
        for (key,value) in [("tokenURL",CJ.string("https://api.linear.app/other")),
                            ("scopes",.object(["read":.string("write")])),
                            ("refreshPolicy",.string("retainIfOmitted"))] {
            var changed = row
            changed[key] = value
            let altered = try OAuthServiceProfile(.object(changed))
            #expect(throws:ComponentAdapterError.denied) { try altered.validateNativeRegistration() }
        }
        let exponent = String(decoding:bytes,as:UTF8.self).replacingOccurrences(of:#""revision":1"#,with:#""revision":1e0"#)
        #expect(throws:StorageError.self) { try OAuthServiceSnapshot(payload:Data(exponent.utf8)) }
    }
}
