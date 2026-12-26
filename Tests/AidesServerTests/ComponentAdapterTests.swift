import AidesCore
import Foundation
import Testing
@testable import AidesServer

private final class AdapterTestBundle {}
private func adapter() -> ComponentAdapterHost {
    var host = ComponentAdapterHost()
    #if DEBUG
    let test = Bundle(for: AdapterTestBundle.self).bundleURL
    host.testRunnerURL = test.deletingLastPathComponent().appendingPathComponent("AidesComponentRunner")
    #endif
    return host
}
private typealias Value = ComponentJSON
private actor AdapterRecorder {
    var requests: [URLRequest] = []
    var audit: [Value] = []
    func add(_ value: Value) { audit.append(value) }
    func request(_ request: URLRequest) { requests.append(request) }
}

private func json(_ text: String) throws -> Value {
    try JSONDecoder().decode(Value.self, from: Data(text.utf8))
}

private func op(_ execution: String, effects: [String] = ["read"]) throws -> Value {
    .object(["effects":.array(effects.map(Value.string)), "execution": try json(execution)])
}

private func response(_ request: URLRequest, _ text: String, status: Int = 200,
                      headers: [String:String] = ["Content-Type":"application/json"]) throws -> (Data, HTTPURLResponse) {
    let url = try #require(request.url)
    return (Data(text.utf8), try #require(HTTPURLResponse(url:url, statusCode:status, httpVersion:nil, headerFields:headers)))
}

struct ComponentAdapterTests {
    private let empty = Value.object([:])

    @Test func boundedProgramAndFiles() async throws {
        let directory = URL(fileURLWithPath:"/private/tmp/aides-test-" + UUID().uuidString, isDirectory:true)
        try FileManager.default.createDirectory(at:directory, withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:directory) }
        var host = adapter()
        host.check = { _ in }
        host.directory = directory
        host.resource = .object(["directoryID": .string(try ComponentAdapterHost.directoryID(directory))])
        let pwd = try op(#"{"adapter":"cli","program":"/bin/pwd","arguments":[]}"#, effects:["read","execute"])
        let result = try await host.execute(operation:pwd, input:empty)
        #expect(result["output"]?.stringValue?.trimmingCharacters(in:.whitespacesAndNewlines) == directory.path)
        let bad = try op(#"{"adapter":"cli","program":"/bin/sh","arguments":[]}"#, effects:["read","execute"])
        await #expect(throws:ComponentAdapterError.denied) { try await host.execute(operation:bad,input:empty) }
        let file = directory.appendingPathComponent("input.txt")
        try Data("synthetic".utf8).write(to:file)
        let read = try op(#"{"adapter":"files","action":"read","name":"input.txt"}"#)
        let copy = try await host.execute(operation:read, input:empty)
        #expect(copy["text"] == .string("synthetic"))
        let list = try op(#"{"adapter":"cli","program":"/bin/ls","arguments":["-1"]}"#, effects:["read","execute"])
        let files = try await host.execute(operation:list, input:empty)
        #expect(files["output"] == .string("input.txt\n"))
        try FileManager.default.removeItem(at:file)
        try FileManager.default.createSymbolicLink(at:file, withDestinationURL:directory)
        await #expect(throws:ComponentAdapterError.denied) { try await host.execute(operation:read,input:empty) }
        try FileManager.default.removeItem(at:directory)
        try FileManager.default.createDirectory(at:directory, withIntermediateDirectories:false)
        await #expect(throws:ComponentAdapterError.conflict) { try await host.execute(operation:pwd,input:empty) }
    }

    @Test func realQuickJSReadBudgetAndIsolation() async throws {
        let calls = AdapterRecorder()
        var host = adapter()
        host.check = { _ in }
        host.read = { id, input in
            guard id == "page" else { throw ComponentAdapterError.denied }
            await calls.add(input)
            return input
        }
        let run = try op(#"{"adapter":"javascript","script":"connector/scripts/example.js","reads":["page"]}"#)
        host.script = """
        function main(input, sdk) {
          if (typeof process !== 'undefined' || typeof fetch !== 'undefined' || typeof std !== 'undefined') throw Error();
          globalThis.privateMarker = 1;
          const rows = [1,2].map(n=>sdk.operations.read("page", {n}));
          return sdk.proposals.create("records", rows, 0);
        }
        """
        let result = try await host.execute(operation:run, input:empty)
        #expect(result["records"]?.arrayValue?.count == 2)
        #expect(await calls.audit.count == 2)
        host.script = "function main(){return typeof privateMarker}"
        #expect(try await host.execute(operation:run, input:empty) == .string("undefined"))
        host.script = "function main(input, sdk){return sdk.operations.read('delete',{})}"
        await #expect(throws: ComponentAdapterError.denied) { try await host.execute(operation:run, input:empty) }
        #expect(await calls.audit.count == 2)
        host.script = "function main(input,sdk){for(let n=0;n<9;n++) sdk.operations.read('page',{n}); return {}}"
        await #expect(throws: (any Error).self) { try await host.execute(operation:run,input:empty) }
        #expect(await calls.audit.count == 10)
    }

    @Test func processCancellationAndLimits() async throws {
        var host = adapter()
        host.check = { _ in }
        let run = try op(#"{"adapter":"javascript","script":"connector/scripts/logic.js"}"#)
        host.script = "function main(){while(true){}}"
        let infinite = host
        let task = Task { try await infinite.execute(operation:run,input:.object([:])) }
        try await Task.sleep(for:.milliseconds(100))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        for body in ["return 'x'.repeat(1200000)", "return new ArrayBuffer(70*1024*1024)", "throw Error()", "while(true){}"] {
            host.script = "function main(){\(body)}"
            await #expect(throws: (any Error).self) { try await host.execute(operation:run,input:empty) }
        }
        host.script = "function main(){return true}"
        #expect(try await host.execute(operation:run,input:empty) == .bool(true))
    }
}

extension ComponentAdapterTests {
    @Test func accountInjectionAndRevocation() async throws {
        let calls = AdapterRecorder()
        var host = adapter()
        host.resource = try json(#"{"origin":"https://api.example.org","repo":"work","owner":"org"}"#)
        host.credential = { "mock-credential" }
        host.check = { value in await calls.add(value) }
        host.transport = { request in
            await calls.request(request)
            return try response(request,#"{"rows":[{"id":"one"}]}"#)
        }
        let list = try op(#"{"adapter":"http","method":"GET","url":"https://api.example.org/repos/{owner}/{repo}","query":["page"],"select":"rows","resultKey":"items"}"#, effects:["read","outbound"])
        let input = try json(#"{"repo":"personal","page":2,"unsent":"private"}"#)
        let value = try await host.execute(operation:list, input:input)
        #expect(value["items"]?.arrayValue?.first?["id"] == .string("one"))
        let sent = await calls.requests
        #expect(sent.count == 1)
        #expect(sent.first?.url?.absoluteString == "https://api.example.org/repos/org/work?page=2")
        #expect(sent.first?.value(forHTTPHeaderField:"Authorization") == "Bearer mock-credential")
        #expect(try JSONEncoder().encode(await calls.audit + [value]).range(of:Data("mock-credential".utf8)) == nil)
        let revoked = AdapterRecorder()
        host.credential = {
            await revoked.add(.bool(true))
            return "new-credential"
        }
        host.check = { _ in
            if await !revoked.audit.isEmpty { throw ComponentAdapterError.denied }
        }
        await #expect(throws:ComponentAdapterError.denied) { try await host.execute(operation:list,input:input) }
        #expect(await calls.requests.count == 1)
    }

    @Test func isolatedBrowserNavigationAndForm() async throws {
        let calls = AdapterRecorder()
        var host = adapter()
        host.resource = try json(#"{"origin":"https://docs.example.org"}"#)
        host.check = { _ in }
        host.transport = { request in
            await calls.request(request)
            return try response(request, "<p>Static</p>", headers:[
                "Set-Cookie":"id=first; Path=/; Secure; HttpOnly", "Content-Type":"text/html"
            ])
        }
        let visit = try op(#"{"adapter":"browser","action":"navigate","url":"https://docs.example.org/start"}"#,
                           effects:["read","outbound"])
        let form = try op(#"{"adapter":"browser","action":"submit","url":"https://docs.example.org/save","body":["name"]}"#,
                          effects:["create","outbound"])
        let input = try json(#"{"name":"hello+world","omit":"not sent"}"#)
        _ = try await host.execute(operation:visit,input:empty)
        _ = try await host.execute(operation:form,input:input)
        host.bindingID = UUID()
        _ = try await host.execute(operation:visit,input:empty)
        let sent = await calls.requests
        #expect(sent.count == 3)
        #expect(sent.first?.value(forHTTPHeaderField:"Cookie") == nil)
        #expect(sent[1].value(forHTTPHeaderField:"Cookie") == "id=first")
        #expect(sent[1].httpBody == Data("name=hello%2Bworld".utf8))
        #expect(sent.last?.value(forHTTPHeaderField:"Cookie") == nil)

        let outside = try op(#"{"adapter":"browser","action":"navigate","url":"https://other.example.org/b"}"#,
                             effects:["read","outbound"])
        await #expect(throws: ComponentAdapterError.denied) { try await host.execute(operation:outside,input:empty) }
        host.check = { value in
            if value["write"] == .bool(true) { throw ComponentAdapterError.denied }
        }
        await #expect(throws: ComponentAdapterError.denied) { try await host.execute(operation:form,input:input) }
        #expect(await calls.requests.count == 3)
        host.transport = { request in
            await calls.request(request)
            return try response(request,"",status:302,headers:["Location":"https://other.example.org/b"])
        }
        await #expect(throws: ComponentAdapterError.failed) { try await host.execute(operation:visit,input:empty) }
        host.transport = { request in
            await calls.request(request)
            return try response(request,"",headers:["Content-Disposition":"attachment","Content-Type":"text/html"])
        }
        await #expect(throws: ComponentAdapterError.failed) { try await host.execute(operation:visit,input:empty) }
        #expect(await calls.requests.count == 5)
        host.transport = { request in
            await calls.request(request)
            try await Task.sleep(for:.seconds(5))
            return try response(request,"")
        }
        let running = host
        let job = Task { try await running.execute(operation:visit,input:.object([:])) }
        try await Task.sleep(for:.milliseconds(50))
        job.cancel()
        await #expect(throws: CancellationError.self) { try await job.value }
        host.transport = { request in
            await calls.request(request)
            return try response(request, "ok", headers:["Content-Type":"text/plain"])
        }
        _ = try await host.execute(operation:visit,input:empty)
        #expect(await calls.requests.last?.value(forHTTPHeaderField:"Cookie") == nil)
    }

    @Test func dispatchUncertaintyNeverRetries() async throws {
        let calls = AdapterRecorder()
        var host = adapter()
        host.resource = try json(#"{"origin":"https://docs.example.org"}"#)
        host.check = { _ in }
        host.transport = { request in
            await calls.request(request)
            throw URLError(.networkConnectionLost)
        }
        let post = try op(#"{"adapter":"http","method":"POST","url":"https://docs.example.org/save","body":["name"]}"#,
                          effects:["create","outbound"])
        await #expect(throws: ComponentAdapterError.unknown) { try await host.execute(operation:post, input:empty) }
        #expect(await calls.requests.count == 1)
        #expect(await calls.requests.first?.value(forHTTPHeaderField:"Idempotency-Key") == host.operationID.uuidString)
    }

    @Test func remoteMCPToolPinAndDroppedWrite() async throws {
        let calls = AdapterRecorder()
        let descriptor = try json(#"{"name":"sample","inputSchema":{"type":"object"}}"#)
        let pin = ComponentAdapterHost.digest(try JSONEncoder.sortedComponent(descriptor))
        let exec = #"{"adapter":"mcp","url":"https://tools.example.org/mcp","tool":"sample","schemaDigest":"\#(pin)","arguments":[]}"#
        let tool = try op(exec, effects:["create","outbound"])
        var host = adapter()
        host.resource = .object(["origin":.string("https://tools.example.org"),"schemaDigest":.string(pin)])
        host.check = { _ in }
        host.transport = { request in
            await calls.request(request)
            if request.httpMethod == "DELETE" {
                #expect(request.value(forHTTPHeaderField:"Mcp-Session-Id") == "synthetic-session")
                return try response(request,"",status:204)
            }
            let message = try JSONDecoder().decode(Value.self, from: request.httpBody ?? Data())
            if message["method"] != .string("initialize") {
                #expect(request.value(forHTTPHeaderField:"Mcp-Session-Id") == "synthetic-session")
            }
            switch message["method"]?.stringValue {
            case "initialize":
                return try response(request,#"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18","capabilities":{"tools":{}}}}"#,
                                    headers:["Content-Type":"application/json","Mcp-Session-Id":"synthetic-session"])
            case "notifications/initialized": return try response(request,"",status:202)
            case "tools/list":
                if await calls.requests.count == 3 {
                    return try response(request,#"{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"sample","inputSchema":{"type":"number"}}]}}"#)
                }
                return try response(request,#"{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"sample","inputSchema":{"type":"object"}}]}}"#)
            case "tools/call":
                if await calls.requests.count == 8 { throw URLError(.timedOut) }
                return try response(request,#"{"jsonrpc":"2.0","id":3,"result":{"content":[{"type":"text","text":"ok"}]}}"#)
            default: throw ComponentAdapterError.invalid
            }
        }
        await #expect(throws: ComponentAdapterError.conflict) { try await host.execute(operation:tool,input:empty) }
        #expect(await calls.requests.count == 4)
        await #expect(throws: ComponentAdapterError.unknown) { try await host.execute(operation:tool,input:empty) }
        #expect(await calls.requests.count == 9)
        host.operationID = UUID()
        let value = try await host.execute(operation:tool,input:empty)
        #expect(value["content"]?.arrayValue?.first?["text"] == .string("ok"))
        let requests = await calls.requests
        #expect(requests.count == 14)
        #expect(requests.filter { $0.httpMethod == "DELETE" }.count == 3)
        #expect(requests.filter { String(decoding:$0.httpBody ?? Data(),as:UTF8.self).contains("tools/call") }.count == 2)
    }
}

extension ComponentAdapterTests {
    @Test func localMCPUsesOnlyPinnedExecutableAndBoundTool() async throws {
        let directory = URL(fileURLWithPath:"/private/tmp/aides-mcp-fixture-" + UUID().uuidString, isDirectory:true)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:directory) }
        let binary = directory.appendingPathComponent("fixture")
        let source = #"""
        #include <stdio.h>
        #include <stdlib.h>
        #include <string.h>
        int main(void) {
            char line[2048];
            if (getenv("HOME") || getenv("PATH")) return 1;
            while (fgets(line,sizeof(line),stdin)) {
                if (strstr(line,"notifications")) continue;
                if (strstr(line,"\"initialize\""))
                    puts("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{\"tools\":{}}}}");
                else if (strstr(line,"list"))
                    puts("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[{\"name\":\"inspect\",\"inputSchema\":{\"type\":\"object\"}}]}}");
                else if (strstr(line,"inspect")) {
                    if (fopen("/etc/hosts","r")) return 2;
                    puts("{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"isolated\"}]}}");
                } else return 3;
                fflush(stdout);
            }
            return 0;
        }
        """#
        let compiler = Process(), feed = Pipe()
        compiler.executableURL = URL(fileURLWithPath:"/usr/bin/clang")
        compiler.arguments = ["-x","c","-","-o",binary.path]
        compiler.standardInput = feed
        try compiler.run()
        try feed.fileHandleForWriting.write(contentsOf: Data(source.utf8))
        try feed.fileHandleForWriting.close()
        compiler.waitUntilExit()
        try #require(compiler.terminationStatus == 0)
        let digest = ComponentAdapterHost.digest(try Data(contentsOf:binary))
        let descriptor = try json(#"{"name":"inspect","inputSchema":{"type":"object"}}"#)
        let pin = ComponentAdapterHost.digest(try JSONEncoder.sortedComponent(descriptor))
        let exec = #"{"adapter":"mcp","program":"fixture","tool":"inspect","schemaDigest":"\#(pin)","arguments":[]}"#
        let tool = try op(exec, effects:["read","execute"])
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let registry = ComponentRegistry(workspace:root)
        var state = ServerState()
        let area = Area(name:"MCP",icon:.book,sortOrder:0)
        state.app.areas = [area]
        let manifest = #"{"id":"sample","name":"Sample","schemaVersion":1,"minAidesVersion":"0.5.0","version":"1.0.0","connectors":[{"id":"local","name":"Local","entry":"connector/local.json"}]}"#
        let connector = #"{"operations":[{"id":"inspect","name":"Inspect","effects":["read","execute"],"availability":["view"],"input":{"type":"object"},"output":{"type":"object"},"execution":\#(exec)}]}"#
        let package = LocalImport(source:"test",files:["component.json":Data(manifest.utf8),"connector/local.json":Data(connector.utf8)])
        try registry.install(package,state:&state)
        let installation = try #require(state.installed?.keys.first)
        var request: [String:Value] = ["area":.id(area.id), "installation":.string(installation), "entry":.string("local"),
                                      "kind":.string("connector"), "operations":.array([.string("inspect")])]
        #expect(throws:(any Error).self) { try state.saveBinding(.object(request),registry:registry) }
        let token = UUID()
        let bytes = try JSONEncoder().encode(["path":directory.path])
        try bytes.write(to:registry.data.appending(path:token.uuidString+".directory"))
        request["directoryToken"] = .id(token)
        try state.saveBinding(.object(request),registry:registry)
        let id = try #require(state.bindings?.first?.id)
        let settings = try #require(state.components.settings[id])
        let measured = try #require(settings["mcpPins"]?["inspect"])
        #expect(measured["digest"] == .string(digest))
        let view = try state.componentCatalog(.object(["area":.id(area.id)]))
        #expect(view["bindings"]?.list.first?["mcpPins"] == nil)
        var host = adapter()
        host.directory = directory
        host.resource = .object(["program":try #require(measured["program"]),"programDigest":try #require(measured["digest"]),
                                 "schemaDigest":try #require(measured["schema"]), "directoryID":try #require(settings["directoryID"])])
        host.check = { _ in }
        let value = try await host.execute(operation:tool,input:empty)
        #expect(value["content"]?.arrayValue?.first?["text"] == .string("isolated"))
        try Data("different".utf8).write(to:binary)
        await #expect(throws: ComponentAdapterError.conflict) { try await host.execute(operation:tool,input:empty) }
    }
}

extension ComponentAdapterTests {
    @Test func revokeWhileScriptIsComputing() async throws {
        actor Access {
            private var ready = false
            private(set) var revokedAt: ContinuousClock.Instant?

            func signalReady() { ready = true }

            func check(_ request: Value) throws {
                // Let the ready read and its postflight check complete. Revoke
                // just after the first successful poll, then deny the next one.
                guard ready, request["execution"] != nil else { return }
                if revokedAt != nil { throw ComponentAdapterError.denied }
                revokedAt = .now
            }
        }
        let access = Access()
        var host = adapter()
        host.check = { try await access.check($0) }
        host.read = { id, _ in
            guard id == "ready" else { throw ComponentAdapterError.invalid }
            await access.signalReady()
            return .bool(true)
        }
        host.script = "function main(input, sdk){sdk.operations.read('ready', {}); while(true){}}"
        let run = try op(#"{"adapter":"javascript","script":"connector/scripts/compute.js","reads":["ready"]}"#)
        await #expect(throws:ComponentAdapterError.denied) { try await host.execute(operation:run,input:empty) }
        let stopped = ContinuousClock.now
        let revokedAt = try #require(await access.revokedAt)
        #expect(stopped - revokedAt < .seconds(2))
    }
}

extension ComponentAdapterTests {
    @Test func reflectedEscapedTokenCannotReachCaller() async throws {
        var host = adapter()
        host.resource = try json(#"{"origin":"https://api.example.org"}"#)
        host.check = { _ in }
        host.credential = { "synthetic/secret" }
        host.transport = { request in
            try response(request,#"{"response":["Bearer synthetic\/secret"]}"#)
        }
        let lookup = try op(#"{"adapter":"http","method":"GET","url":"https://api.example.org/search"}"#,
                            effects:["read","outbound"])
        await #expect(throws:ComponentAdapterError.failed) { try await host.execute(operation:lookup,input:empty) }
    }
}
