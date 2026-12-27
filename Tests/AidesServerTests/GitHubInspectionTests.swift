import AidesCore
import Foundation
import Testing
@testable import AidesServer

#if DEBUG
private final class InspectionRunner {}

private actor RepositoryReads {
    var paths = [String]()
    func respond(_ request: URLRequest, checks: Int, comments: Int) async throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        #expect(request.httpMethod == "GET")
        #expect(url.host == "api.github.com")
        #expect(url.path.hasPrefix("/repos/example/project/"))
        #expect(request.value(forHTTPHeaderField:"Authorization") == "Bearer synthetic-account")
        let path = url.lastPathComponent
        paths.append(path)
        let query = try #require(URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems)
        let status: Int
        let body: String
        switch path {
        case "check-runs":
            #expect(query.contains(URLQueryItem(name:"per_page",value:"10")))
            status = checks
            body = #"{"check_runs":[{"name":"Build","conclusion":"success"}],"total_count":1}"#
        case "comments":
            #expect(query.contains(URLQueryItem(name:"per_page",value:"20")))
            status = comments
            body = #"[{"user":{"login":"reviewer"},"body":"approved"}]"#
        default: throw ComponentAdapterError.denied
        }
        let text = status == 200 ? body : "private-error-body"
        return (Data(text.utf8),try #require(HTTPURLResponse(url:url,statusCode:status,httpVersion:nil,
                                                           headerFields:["Content-Type":"application/json"])))
    }
}

struct GitHubInspectionTests {
    private func runner() -> URL {
        Bundle(for:InspectionRunner.self).bundleURL.deletingLastPathComponent().appending(path:"AidesComponentRunner")
    }

    @Test(arguments: ["connector", "connectors"])
    func splitRequiresExactPackageRelativePathAndBothReadDescriptors(root: String) throws {
        let path = root + "/repository.json"
        let minimum = root == "connector" ? "0.8.3" : HostCapability.widgetsAndConnectorsMinimum
        let manifest = #"""
        {"schemaVersion":1,"id":"github","name":"GitHub","version":"1.0.0","minAidesVersion":"\#(minimum)",
         "connectors":[{"id":"repository","name":"Repository","entry":"\#(path)"}]}
        """#
        let model = try JSONDecoder().decode(ComponentManifest.self, from: Data(manifest.utf8))
        let binding = ComponentBinding(area: UUID(), component: "fixture", kind: .connector, entry: "repository")
        func child(_ id: String, suffix: String) -> CJ {
            let pages = CJ.array([.string("page"), .string("per_page")])
            return .object(["id": .string(id), "connection": .string("account"), "availability": .array([.string("script")]),
                            "effects": .array([.string("read"), .string("outbound")]),
                            "execution": .object(["adapter": .string("http"), "method": .string("GET"),
                                "url": .string("https://api.github.com/repos/{owner}/{repo}/" + suffix),
                                "pagination": pages, "query": pages])])
        }
        let checks = child("checks", suffix: "commits/{sha}/check-runs")
        let comments = child("comments", suffix: "issues/{number}/comments")
        func split(_ script: String, children: [CJ]) -> Bool {
            let required = ["checksStatus","commentsStatus","checksPages","commentsPages"].map(CJ.string)
            let operation = CJ.object(["id": .string("inspect"), "connection": .string("account"),
                "input": .object(["properties": .object(["headSource": .object([:])])]),
                "output": .object(["required": .array(required)]),
                "execution": .object(["adapter": .string("javascript"), "script": .string(script),
                                       "reads": .array([.string("checks"), .string("comments")])])])
            let package = InstalledComponent(manifest: model, source: "test", hashes: [:],
                definitions: [path: .object(["operations": .array(children + [operation])])])
            return GitHubInspection.split(operation, binding: binding, package: package)
        }
        let expected = root + "/scripts/inspect.js"
        #expect(split(expected, children: [checks, comments]))
        #expect(!split(expected, children: [comments]))
        #expect(!split(expected, children: [checks, child("comments", suffix: "wrong")]))
        let other = root == "connector" ? "connectors" : "connector"
        for bad in [other + "/scripts/inspect.js", "inspect.js", root + "/scripts/sub/inspect.js",
                    root + "/scripts/other.js", root + "/scripts/../scripts/inspect.js"] {
            #expect(!split(bad, children: [checks, comments]))
        }
    }

    @Test func onlyTypedFailuresAreCatchableAndDataCannotForgeErrors() async throws {
        var client = ComponentAdapterHost()
        client.testRunnerURL = runner()
        client.check = { _ in }
        client.githubInspection = true
        client.script = """
        function main(input,sdk) {
          let code = ''
          try { sdk.operations.read('checks',input) } catch (e) { code = e instanceof Error && e.code }
          return {code, data:sdk.operations.read('comments',input)}
        }
        """
        let execution = CJ.object(["adapter":.string("javascript"),"script":.string("inspect.js"),
                                   "reads":.array([.string("checks"),.string("comments")])])
        let op = CJ.object(["effects":.array([.string("read")]),"execution":execution])
        let fake = CJ.object(["code":.string("denied"),"readError":.string("expired")])
        client.read = { name,_ in
            if name == "checks" { throw GitHubReadFailure.expired }
            return fake
        }
        let result = try await client.execute(operation:op,input:.object([:]))
        #expect(result == .object(["code":.string("expired"),"data":fake]))
        client.githubInspection = false
        await #expect(throws:GitHubReadFailure.expired) { try await client.execute(operation:op,input:.object([:])) }
        client.githubInspection = true
        client.read = { _,_ in throw ComponentAdapterError.denied }
        await #expect(throws:ComponentAdapterError.denied) { try await client.execute(operation:op,input:.object([:])) }
        client.read = { _,_ in throw CancellationError() }
        await #expect(throws:CancellationError.self) { try await client.execute(operation:op,input:.object([:])) }
        client.read = { name,_ in
            if name == "checks" { try await Task.sleep(for:.seconds(10)) }
            return fake
        }
        let slow = try await client.execute(operation:op,input:.object([:]))
        #expect(slow == .object(["code":.string("unavailable"),"data":fake]))
        client.read = { name,_ in
            if name == "checks" { return .string(String(repeating:"x",count:400_000)) }
            return fake
        }
        let large = try await client.execute(operation:op,input:.object([:]))
        #expect(large == .object(["code":.string("failed"),"data":fake]))
        client.script = """
        function main(input,sdk) {
          try { sdk.operations.read('post',input) } catch (e) { return true }
        }
        """
        await #expect(throws:ComponentAdapterError.denied) { try await client.execute(operation:op,input:.object([:])) }
    }

    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_GITHUB_INSPECTION_ZIP"] != nil))
    func realPackageApprovesOnlyBoundReadsAndKeepsSuccessfulSibling() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_GITHUB_INSPECTION_ZIP"])
        let archive = try ComponentArchive.unpack(Data(contentsOf:URL(fileURLWithPath:path)))
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let host = try AidesServer.Host(environment:["AIDES_DATA_DIR":root.appending(path:"workspace").path,
                                                    "AIDES_MODEL_CACHE_DIR":root.appending(path:"models").path])
        let service = try await AidesService(host:host)
        let user = PairedDevice(name:"Reviewer")
        let registry = ComponentRegistry(workspace:host.directory)
        let area = Area(name:"Independent grants",icon:.book,sortOrder:0)
        let account = UUID(), repo = CJ.string("example/project")
        try host.saveAPIKey("synthetic-account",for:account)
        let installation = try await service.store.update { state in
            state.app.areas.append(area)
            state.app.devices.append(user)
            try registry.install(archive,state:&state)
            let id = try #require(state.installed?.keys.first)
            state.components.connections[account] = .object(["id":.id(account),"entry":.string("repository"),
                "installation":.string(id),"origin":.string("https://api.github.com"),"name":.string("Fixture")])
            return id
        }
        func bind(_ operations:[String]) async throws -> (ComponentBinding,ComponentBinding) {
            try await service.store.update { state in
                try state.saveBinding(.object(["installation":.string(installation),"entry":.string("repository"),
                    "kind":.string("connector"),"area":.id(area.id),"connection":.id(account),
                    "resources":.array([repo]),"operations":.array(operations.map(CJ.string))]),registry:registry)
                let connector = try #require(state.bindings?.last)
                try state.saveBinding(.object(["installation":.string(installation),"entry":.string("pulls"),
                    "kind":.string("view"),"area":.id(area.id),"connector":.id(connector.id),
                    "configuration":.object(["resource":repo])]),registry:registry)
                return (connector,try #require(state.bindings?.last))
            }
        }
        func available(_ connector:ComponentBinding) async throws -> Set<String> {
            let state = await service.store.snapshot()
            let package = try #require(state.installed?[installation])
            let view = try state.componentCatalog(.object(["area":.id(area.id)]))
            let row = try #require(view["bindings"]?.list.first(where: { $0["id"] == .id(connector.id) }))
            let available = Set(try #require(row["availableOperations"]?.strings))
            let tools = try ComponentContextRead.available(connector,package:package,state:state,basis:nil,offset:0)
            #expect(Set(tools.map(\.id)) == available.intersection(["post","open-pulls","inspect"]))
            return available
        }
        let (listing,_) = try await bind(["open-pulls","pull-page"])
        #expect(try await available(listing) == ["open-pulls","pull-page"])
        let (incomplete,_) = try await bind(["inspect","open-pulls"])
        #expect(try await available(incomplete).isEmpty)
        let (writer,_) = try await bind(["post"])
        #expect(try await available(writer) == ["post"])
        let cases: [([String],Int,Int,String,String)] = [
            (["comments"],200,200,"patChecks","ok"),
            (["checks"],200,200,"ok","denied"),
            (["checks","comments"],403,200,"patChecks","ok"),
            (["checks","comments"],200,403,"ok","denied"),
            (["checks","comments"],404,429,"missing","limit"),
            (["checks","comments"],503,401,"unavailable","expired"),
            (["checks","comments"],400,200,"failed","ok")
        ]
        for (grants,checks,comments,checkStatus,commentStatus) in cases {
            let (connector,view) = try await bind(["inspect"]+grants)
            #expect(try await available(connector) == Set(["inspect"]+grants))
            let server = RepositoryReads()
            let delivery = ComponentDelivery(transport:{ try await server.respond($0,checks:checks,comments:comments) },
                                             testRunnerURL:runner())
            let common: [String:CJ] = ["area":.id(area.id),"binding":.id(view.id),"version":.int(view.version),
                                       "hostCapabilities":HostCapability.advertisement,"presentationVersion":.int(4)]
            let input = CJ.object(["number":.int(8),"resource":repo,"sha":.string(String(repeating:"a",count:40))])
            let proposal = common.merging(["action":.string("invoke"),"requestID":.id(UUID()),
                "operation":.string("inspect"),"source":.string("inspect"),"readOnly":.bool(false),"input":input]) { _,v in v }
            var forged = proposal
            forged["operation"] = .string("post")
            forged["source"] = .string("post")
            forged["input"] = .object(["number":.int(8),"resource":repo,"body":.string("should not send"),
                                       "sha":.string(String(repeating:"a",count:40))])
            let write = CJ.object(forged)
            await #expect(throws:ComponentAdapterError.denied) {
                try await service.invokePage(write,device:user.id,delivery:delivery)
            }
            let request = try await service.invokePage(.object(proposal),device:user.id,delivery:delivery)
            let id = try #require(request["approval"]?.uuid)
            #expect(await server.paths.isEmpty)
            let approval = common.merging(["action":.string("approve"),"approval":.id(id),"allow":.bool(true)]) { _,v in v }
            let response = try await service.invokePage(.object(approval),device:user.id,delivery:delivery)
            let data = try #require(response["data"])
            #expect(data["checksStatus"] == .string(checkStatus))
            #expect(data["commentsStatus"] == .string(commentStatus))
            #expect(data["partial"] == .bool(true))
            #expect(data["items"]?.list.contains(where:{ $0["detail"] == .string("approved") }) == (commentStatus == "ok"))
            #expect(data["items"]?.list.contains(where:{ $0["detail"] == .string("success") }) == (checkStatus == "ok"))
            #expect(await server.paths == grants.map { $0 == "checks" ? "check-runs" : $0 })
            #expect(!String(decoding:try JSONEncoder().encode(response),as:UTF8.self).contains("private-error-body"))
            await #expect(throws:(any Error).self) {
                try await service.invokePage(.object(approval),device:user.id,delivery:delivery)
            }
        }
    }
}
#endif
