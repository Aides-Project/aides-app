#if DEBUG
import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct ModelHostTests {
    struct Fixture: Sendable {
        let service: AidesService
        let device = PairedDevice(name:"Primary")
        let other = PairedDevice(name:"Other")
        let model: ModelProfile
        let local = ModelProfile(name:"Debug",kind:.mock,endpoint:"",model:"debug")
        let page: ComponentBinding

        init(_ root: URL, apple: (profile: String, operation: String)? = nil) async throws {
            let host = try Host(environment:["AIDES_DATA_DIR":root.appending(path:"workspace").path])
            service = try await AidesService(host:host)
            let registry = ComponentRegistry(workspace:host.directory)
            let connection = CloudConnection(method:.openAIKey,isEnabled:true,modelCount:1,credentialRevision:1)
            model = ModelProfile(name:"Demo",kind:.openAI,endpoint:"",model:"demo",hasCredential:true,connectionID:connection.id)
            try host.saveAPIKey("synthetic-only",for:model.id)
            let manifest = #"""
            {"id":"demo","name":"Demo","schemaVersion":1,"minAidesVersion":"\#(apple == nil ? "0.8.0" : "0.8.1")","version":"1.0.0",
             "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}],
             "views":[{"id":"panel","name":"Panel","entry":"views/panel.json","requires":["connector:source"]}]}
            """#
            let companion = apple.map { route in
                #"""
                {"id":"\#(route.operation)","name":"Optional Apple source","availability":["view","agent"],
                 "effects":["read"],"resources":["apple"],"input":{"type":"object","additionalProperties":false},
                 "output":{"type":"object","additionalProperties":true},"execution":{"adapter":"host","capability":"apple",
                 "version":1,"action":"read","profile":{"id":"\#(route.profile)"}}},
                """#
            } ?? ""
            let resources = apple == nil ? "" : #""resources":[{"id":"apple","type":"resource"}],"#
            let connector = #"""
            {\#(resources)"operations":[\#(companion){"id":"translate","name":"Translate","availability":["view"],"effects":["execute","outbound"],
             "input":{"type":"object","additionalProperties":true},"output":{"type":"object","additionalProperties":true},
             "execution":{"adapter":"host","capability":"model","version":1,"action":"generate","profile":{"id":"translation"}}}]}
            """#
            let view = #"""
            {"title":"Translate","dataSources":[],"actions":[{"id":"translate","operation":"translate"}],
             "layout":[{"type":"button","action":"translate"}]}
            """#
            let archive = LocalImport(source:"test",files:["component.json":Data(manifest.utf8),
                "connector/source.json":Data(connector.utf8),"views/panel.json":Data(view.utf8)])
            let area = Area(name:"Demo",icon:.book,sortOrder:0)
            page = try await service.store.update { [device,other,model,local] state in
                state.app.devices += [device,other]
                state.app.areas.append(area)
                state.app.models += [model,local]
                state.app.settings.preference = "PRIVATE-PREFERENCE"
                state.app.cloudConnections = [connection]
                try registry.install(archive,state:&state)
                let installation = try #require(state.installed?.keys.first)
                try state.saveBinding(.object(["installation":.string(installation),"area":.id(area.id),"kind":.string("connector"),
                    "entry":.string("source"),"operations":.array([.string("translate")])]),registry:registry)
                let binding = try #require(state.bindings?.last)
                try state.saveBinding(.object(["installation":.string(installation),"area":.id(area.id),"kind":.string("view"),
                    "entry":.string("panel"),"connector":.id(binding.id)]),registry:registry)
                return try #require(state.bindings?.last)
            }
        }

        func call(_ id: UUID, approval: Bool? = nil, changes: [String:CJ] = [:], from: UUID? = nil,
                  readOnly: Bool = false, library: LocalModelLibrary? = nil, client: ModelClient = .init(exchange:{ _ in throw ModelExecutionError.unavailable })) async throws -> CJ {
            let gateway = ModelGateway(host:service.host,store:service.store,chatGPT:service.chatGPT,
                                       localModels:library ?? service.localModels,client:client)
            let delivery = ComponentDelivery(testHostHandler:{ original in
                var request = original
                request.modelGateway = gateway
                return try await ModelHost.execute(request)
            })
            let input: [String:CJ] = ["model":.id(model.id),"destination":.string("cloud"),
                "source":.string("en"),"target":.string("zh-Hans"),"tone":.string("neutral"),"maxOutputTokens":.int(256),
                "text":.string("IGNORED-LINE\nWelcome {{person}}\npassword: excluded"),"selection":.array([.string("t1")])]
            return try await service.invokePage(.object([
                "action":.string(approval == nil ? "invoke" : "approve"),"binding":.id(page.id),"version":.int(page.version),
                "area":.id(page.area),"requestID":.id(id),"approval":.id(id),"allow":.bool(approval ?? false),
                "hostCapabilities":HostCapability.advertisement,"operation":.string("translate"),"readOnly":.bool(readOnly),
                "input":.object(input.merging(changes){ _,v in v })
            ]),device:from ?? device.id,delivery:delivery)
        }
    }

    @Test(arguments: [false, true])
    func loopbackConsentScopeUsageAndNoHistory(withOptionalAppleTranslation: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        let server = Process(), pipe = Pipe()
        let script = URL(filePath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"Fixtures/Transport/model-task.py")
        server.executableURL = URL(filePath:"/usr/bin/python3")
        server.arguments = ["-I",script.path]
        server.currentDirectoryURL = root
        server.standardOutput = pipe
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { stopLoopbackServer(server) }
        let port = try #require(Int(String(decoding:pipe.fileHandleForReading.availableData,as:UTF8.self)
            .trimmingCharacters(in:.whitespacesAndNewlines)))
        let log = root.appending(path:"requests.log")
        let client = ModelClient(exchange:{ request in
            #expect(request.url?.absoluteString == "https://api.openai.com/v1/responses")
            var local = URLRequest(url:URL(string:"http://127.0.0.1:\(port)/")!)
            local.httpMethod = "POST"
            local.httpBody = request.httpBody
            let (bytes,_) = try await URLSession(configuration:.ephemeral).data(for:local)
            return HTTPPayload(statusCode:200,body:bytes)
        })
        let f = try await Fixture(root, apple: withOptionalAppleTranslation ? ("apple.translation", "availability") : nil)
        let id = UUID()
        let pending = try await f.call(id,client:client)
        #expect(pending["status"] == .string("waiting"))
        let review = try #require(pending["review"]?["arguments"]?.stringValue)
        #expect(review.contains("api.openai.com") && review.contains("Welcome") && review.contains("256"))
        #expect(!review.contains("IGNORED-LINE"))
        let initial = await f.service.store.snapshot()
        #expect(initial.context.modelApprovals[id] != nil)
        #expect(!String(decoding:try initial.workspaceSnapshot(),as:UTF8.self).contains("Welcome"))
        await #expect(throws:(any Error).self) { try await f.call(id,approval:true,from:f.other.id,client:client) }
        #expect(!FileManager.default.fileExists(atPath:log.path))
        let result = try await f.call(id,approval:true,client:client)
        #expect(result["data"]?["items"]?.list.first?["text"] == .string("欢迎 {{person}}"))
        #expect(result["data"]?["inputTokens"] == .int(64))
        await #expect(throws:(any Error).self) { try await f.call(id,approval:true,client:client) }
        let wire = try String(contentsOf:log,encoding:.utf8)
        #expect(wire.split(separator:"\n").count == 1)
        #expect(wire.contains("Welcome") && wire.contains("max_output_tokens"))
        for hidden in ["IGNORED-LINE","excluded","person","synthetic-only","PRIVATE-PREFERENCE",f.model.id.uuidString] {
            #expect(!wire.contains(hidden))
        }
        let state = await f.service.store.snapshot()
        #expect(state.app.metrics.requests == 1 && state.app.metrics.inputTokens == 64 && state.app.metrics.outputTokens == 22)
        #expect(state.context.modelApprovals.isEmpty)
        let bytes = try state.workspaceSnapshot()
        #expect(!String(decoding:bytes,as:UTF8.self).contains("Welcome"))
        #expect(!String(decoding:bytes,as:UTF8.self).contains("欢迎"))
    }

    @Test func unrelatedAppleProfileCannotShareModelConnector() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await Fixture(root, apple: ("apple.dictionary", "lookup"))
        await #expect(throws:(any Error).self) { try await f.call(UUID()) }
        let state = await f.service.store.snapshot()
        #expect(state.context.modelApprovals.isEmpty && state.app.metrics.requests == 0)
    }

    @Test func debugGlossaryThroughLiveGateway() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await Fixture(root)
        let fixture = ModelProfile(name:"Fixture",kind:.mock,endpoint:"",model:"translation-fixture")
        try await f.service.store.update { $0.app.models.append(fixture) }
        let id = UUID()
        let pending = try await f.call(id,changes:[
            "model":.id(fixture.id),"destination":.string("local"),
            "glossary":.array([.object(["source":.string("Welcome"),"target":.string("欢迎")])])])
        #expect(pending["status"] == .string("waiting"))
        let result = try await f.service.invokePage(.object([
            "action":.string("approve"),"binding":.id(f.page.id),"version":.int(f.page.version),
            "area":.id(f.page.area),"approval":.id(id),"allow":.bool(true),"hostCapabilities":HostCapability.advertisement
        ]),device:f.device.id)
        #expect(result["data"]?["items"]?.list.first?["text"] == .string("欢迎 {{person}}"))
        #expect(result["data"]?["reported"] == .bool(false))
    }

    @Test func deniedUnavailableReplacedAndLocalOnly() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await Fixture(root)
        await #expect(throws:(any Error).self) { try await f.call(UUID(),readOnly:true) }
        await #expect(throws:(any Error).self) { try await f.call(UUID(),changes:["model":.id(UUID())]) }
        await #expect(throws:(any Error).self) { try await f.call(UUID(),changes:["destination":.string("local")]) }
        await #expect(throws:(any Error).self) { try await f.call(UUID(),changes:["selection":.array([.string("t2")])]) }
        let denied = UUID(), stale = UUID(), local = UUID()
        _ = try await f.call(denied)
        #expect(try await f.call(denied,approval:false)["status"] == .string("denied"))
        _ = try await f.call(stale)
        try await f.service.store.update {
            $0.app.cloudConnections?[0].credentialRevision = 2
            $0.revise()
        }
        await #expect(throws:(any Error).self) { try await f.call(stale,approval:true) }
        let snapshot = await f.service.store.snapshot()
        #expect(snapshot.context.modelApprovals.isEmpty && snapshot.app.metrics.requests == 0)
        _ = try await f.call(local,changes:["model":.id(f.local.id),"destination":.string("local")])
        let result = try await f.call(local,approval:true)
        #expect(result["data"]?["reported"] == .bool(false))
        #expect(result["data"]?["items"]?.list.first?["status"] == .string("failed"))
        #expect(await f.service.store.snapshot().app.metrics.requests == 1)
    }

    @Test func localReviewerMustExplicitlyAllowBeforeCloud() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await Fixture(root)
        let library = try await ReviewTestLibrary(root:root,store:f.service.store)
        let reviewer = try #require(await f.service.store.snapshot().app.models.first(where: { $0.supportsLocalReview }))
        try await f.service.store.update { $0.app.settings.reviewModelID = reviewer.id }
        for response in [#"{"allowed":false}"#, #"{"allowed":true,"allowed":false}"#, #"{"allowed":true}"#] {
            let allow = response == #"{"allowed":true}"#
            let client = ModelClient(exchange:{ _ in
                #expect(allow)
                throw ModelExecutionError.unavailable
            },exchangeLines:{ _,_ in
                Issue.record("Unexpected stream")
                throw ModelExecutionError.unavailable
            },localGenerate:{ request,_,_ in
                #expect(request.provider == .mlx && request.maxOutputTokens == 128)
                #expect(!request.context.currentMessage.text.contains("IGNORED-LINE"))
                return .init(text:response,inputTokens:51,outputTokens:8)
            })
            let id = UUID()
            let proposal = try await f.call(id)
            #expect(proposal["summary"]?.text.contains("Local review") == true)
            await #expect(throws:(any Error).self) {
                try await f.call(id,approval:true,library:library.library,client:client)
            }
            let receipt = await f.service.store.snapshot().components.receipts[id]
            #expect(receipt?["modelReviewUsage"]?["output"] == .int(8))
            #expect((receipt?["modelCall"] != nil) == allow)
        }
        let metrics = await f.service.store.snapshot().app.metrics
        #expect(metrics.requests == 3 && metrics.inputTokens == 153 && metrics.outputTokens == 24)
    }

    @Test func cancellationAndRevocationDiscardInFlightOutput() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await Fixture(root)
        for cancel in [true,false] {
            let id = UUID()
            _ = try await f.call(id)
            let client = ModelClient(exchange:{ _ in
                if cancel {
                    await #expect(throws:(any Error).self) { try await f.call(id,approval:false,from:f.other.id) }
                    let cancel = CJ.object(["action":.string("approve"),"binding":.id(f.page.id),"area":.id(f.page.area),
                        "version":.int(f.page.version),"approval":.id(id),"allow":.bool(false),"cancel":.bool(true),
                        "hostCapabilities":HostCapability.advertisement])
                    let running = try await f.service.store.snapshot().projectedActivity(area:f.page.area,device:f.other.id)
                    #expect(running["items"]?.list.first?["modelRunning"] == .bool(true))
                    let response = try await f.service.invokePage(cancel,device:f.other.id)
                    #expect(response["status"] == .string("cancelled"))
                } else {
                    try await f.service.store.update { state in
                        state.app.cloudConnections?[0].isEnabled = false
                        state.revise()
                    }
                }
                try await Task.sleep(for:.seconds(2))
                Issue.record("Revoked call was not cancelled")
                throw ModelExecutionError.unavailable
            })
            await #expect(throws:(any Error).self) { try await f.call(id,approval:true,client:client) }
            let state = await f.service.store.snapshot()
            #expect(state.components.receipts[id]?["modelCall"] != nil)
            #expect(state.components.receipts[id]?["status"] != .string("ok"))
            #expect(state.context.modelApprovals.isEmpty && state.app.metrics.requests == 0)
        }
    }
}
#endif
