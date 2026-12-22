#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct CloudflareTests {
    @Test func isolatedWorkspace() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = Process(), pipe = Pipe()
        let script = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/Transport/cloudflare.py")
        server.executableURL = URL(filePath: "/usr/bin/python3")
        server.arguments = ["-I", script.path]
        server.currentDirectoryURL = root
        server.standardOutput = pipe
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { server.terminate(); server.waitUntilExit() }
        let line = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in: .whitespacesAndNewlines)))
        let anchor = try Data(contentsOf: root.appending(path: "ca.der"))
        let transport = ServiceTransport(loopbackTestAnchor: anchor, port: port)
        let delivery = ComponentDelivery(testHostHandler: {
            try await ServiceHost.execute($0, transport: transport)
        })
        let host = try Host(environment:["AIDES_DATA_DIR":root.appending(path:"workspace").path])
        let service = try await AidesService(host:host)
        let owner = PairedDevice(name:"Host"), remote = PairedDevice(name:"Remote")
        let area = Area(name:"Area",icon:.book,sortOrder:0)
        let manifest = #"""
        {"id":"demo","name":"Demo","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
         "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}],
         "views":[{"id":"panel","name":"Panel","entry":"views/panel.json","requires":["connector:source"]}]}
        """#
        let routes = CloudflareService.routes.filter { $0.action != "refresh" }
        let names = routes.map(\.operation)
        let descriptors = routes.map { route in
            let action = route.action
            return #"""
            {"id":"\#(route.operation)","name":"Test","effects":["\#(action)","outbound"],"availability":["view"],
             "connection":"cloudflare","resources":["item"],"input":{"type":"object","additionalProperties":true},
             "output":{"type":"object","additionalProperties":true},
             "execution":{"adapter":"host","capability":"service","action":"\#(action)","version":1,"profile":{"id":"cloudflare"}}}
            """#
        }
        let body = #"""
        {"connections":[{"id":"cloudflare","origin":"https://api.cloudflare.com"}],"resources":[{"id":"item"}],
         "operations":[\#(descriptors.joined(separator:","))]}
        """#
        let sources = routes.filter { $0.action == "read" }.map { #"{"id":"\#($0.operation)","operation":"\#($0.operation)"}"# }
        let actions = routes.filter { $0.action != "read" }.map { #"{"id":"\#($0.operation)","operation":"\#($0.operation)"}"# }
        let view = #"""
        {"title":"Panel","dataSources":[\#(sources.joined(separator:","))],"actions":[\#(actions.joined(separator:","))],
         "layout":[{"type":"text","text":"Cloudflare"}]}
        """#
        let archive = LocalImport(source:"test",files:["component.json":Data(manifest.utf8),
            "connector/source.json":Data(body.utf8),"views/panel.json":Data(view.utf8)])
        let registry = ComponentRegistry(workspace:host.directory)
        let installation = try await service.store.update { state in
            state.app.devices += [owner,remote]
            var profile = DeviceProfile(owner.id,alias:"Host",enabled:false)
            profile.verifiedHost = true
            state.devices = DeviceBoard()
            state.devices?.host = owner.id
            state.devices?.profiles = [profile]
            state.app.areas.append(area)
            try registry.install(archive,state:&state)
            let id = try #require(state.installed?.values.first?.installation)
            state.components.areaMembers = [area.id:[id.uuidString]]
            return id
        }
        func manage(_ action: String, _ values: [String:CJ]) async throws -> CJ {
            var fields = values
            fields["action"] = .string(action)
            fields["hostCapabilities"] = HostCapability.advertisement
            fields["revision"] = .int(await service.store.snapshot().contextRevision ?? 0)
            return try await OperationGateway(registry:registry).manage(.object(fields),device:owner.id,service:service)
        }
        let account = String(repeating:"a",count:32)
        let zone = account + "/" + String(repeating:"b",count:32)
        let wrong = account + "/" + String(repeating:"c",count:32)
        let other = String(repeating:"d",count:32)
        let resources = [account, zone, wrong, other, account+"/worker/demo", account+"/pages/site", account+"/r2/bucket"]
        let connected = try await manage("connect", [
            "installation":.id(installation),"entry":.string("source"),"origin":.string(CloudflareService.origin),
            "declaration":.string("cloudflare"),"name":.string("Fixture"),"method":.string("token"),
            "subject":.string(account),"scopes":.array(CloudflareService.permissions.map(CJ.string)),"secret":.string("fixture")])
        let id = try connected.identifier("connection")
        let page = try await service.store.update { state in
            try state.saveBinding(.object(["installation":.id(installation),"area":.id(area.id),"kind":.string("connector"),
                "entry":.string("source"),"resources":.array(resources.map(CJ.string)), "connection":.id(id),
                "operations":.array(names.map(CJ.string))]),registry:registry)
            let source = try #require(state.bindings?.last)
            try state.saveBinding(.object(["installation":.id(installation),"area":.id(area.id),"kind":.string("view"),
                "entry":.string("panel"),"connector":.id(source.id)]),registry:registry)
            return try #require(state.bindings?.last)
        }
        func call(_ name: String, _ input: [String:CJ] = [:], key: UUID = UUID(), allow: Bool = true) async throws -> CJ {
            try await service.invokePage(.object(["action":.string(name == "approve" ? "approve" : "invoke"),
                "hostCapabilities":HostCapability.advertisement,"binding":.id(page.id),"version":.int(page.version),
                "area":.id(area.id),"operation":.string(name),"approval":.id(key),"allow":.bool(allow),
                "requestID":.id(key),"readOnly":.bool(routes.contains { $0.action == "read" && $0.operation == name }),
                "input":.object(input)]),device:remote.id,delivery:delivery)
        }
        let calls = root.appending(path: "calls")
        await #expect(throws: ComponentAdapterError.denied) { try await call("zones", ["resource":.string(other)]) }
        #expect(!FileManager.default.fileExists(atPath:calls.path))
        await #expect(throws: ComponentAdapterError.denied) { try await call("zone", ["resource":.string(wrong)]) }
        let selection: [String:CJ] = ["resource":.string(zone)]
        #expect(try await call("zone", selection)["data"]?["zone"] == .string("test.example"))
        #expect(try await call("zones", ["resource":.string(account)])["data"]?["next"] == .string("2"))
        #expect(try await call("zones", ["resource":.string(account), "cursor":.string("2")])["data"]?["next"] == nil)
        #expect(try await call("zones", ["resource":.string(account), "cursor":.string("3")])["data"]?["retryAfter"] == .int(21))
        for (name, index, title) in [("workers",0,"demo"), ("versions",4,"v1"), ("deployments",4,"prod"),
                                     ("pages",0,"site"), ("pagedeployments",5,"preview"), ("buckets",0,"bucket"),
                                     ("certificates",1,"cert")] {
            let result = try await call(name, ["resource":.string(resources[index])])["data"]
            #expect(result?["items"]?.list.first?["title"] == .string(title))
            #expect(!String(decoding:try JSONEncoder().encode(result),as:UTF8.self).contains("never"))
        }
        #expect(try await call("settings",selection)["data"]?["status"] == .string("partial"))
        await #expect(throws: ComponentAdapterError.denied) { try await call("versions",selection) }
        let profile = try #require(try CloudflareOAuth.profile(.init(clientID: "fixture", remoteScopes: ["account.read":["account.read"]])))
        let callback = try await OAuthCallback(provider:profile,expiry:.now + .seconds(30))
        defer { callback.close() }
        let state = await service.store.snapshot()
        for tenant in [account, other] {
            let person = try HostAccount(registration:.object([
                "installation":.id(installation),"entry":.string("source"),"origin":.string(CloudflareService.origin),
                "declaration":.string("cloudflare"),"name":.string("Fixture"),"method":.string("oauth"),
                "hostCapabilities":HostCapability.advertisement,"subject":.string(tenant),"scopes":.array([.string("account.read")])]),
                id:UUID(),generation:UUID(),owner:owner.id,state:state,oauth:true)
            let (url, reg) = try await profile.begin(person, callback:callback,transport:transport)
            #expect(url.absoluteString.contains("code_challenge_method=S256"))
            do {
                _ = try await profile.exchange(.code("synthetic",callback),account:person,registration:reg,transport:transport)
                #expect(tenant == account)
            } catch ComponentAdapterError.denied { #expect(tenant == other) }
        }
    }
}
#endif
