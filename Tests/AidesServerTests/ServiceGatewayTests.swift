#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor ServiceSink {
    var data = Data()
    func append(_ bytes: Data) { data.append(bytes) }
}

private enum SyntheticService: ServiceAdapter {
    static let routes: [ServiceRoute] = ["read", "update", "forbidden", "downgrade"].map { name in
        ServiceRoute(profile: "test", operation: name,
                     action: ["update", "downgrade"].contains(name) ? "update" : "read",
                     origin: "https://origin.test", endpoint: .official("https://origin.test/v1"),
                     methods: ["token"], scopes: [name == "forbidden" ? "admin" : name],
                     callers: ["view"], inputs: ["resource", "version", "value"])
    }

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let request = session.request
        guard try session.principal().subject == "tenant", let key = request.selector,
              key == "a" else { throw ComponentAdapterError.denied }
        switch request.action {
        case "read":
            if let tag = request.input["version"]?.stringValue {
                let sink = ServiceSink()
                try await session.stream(path: [key], etag: tag, total: 1_048_578, limit: 2 << 20) {
                    await sink.append($0)
                }
                let expected = Data(repeating: 65, count: 1 << 20) + Data("BC".utf8)
                return .object(["ok": .bool(await sink.data == expected)])
            }
            let first = try await session.send(.get, path: [key])
            try first.requireSuccess()
            let initial = try session.endpoint().url(segments: [key])
            var pages = ServicePagination(initial: initial)
            let link = initial.absoluteString + "?page=2"
            do {
                _ = try await session.next(link + "&tenant=other", pages: &pages) { items in
                    items == [URLQueryItem(name: "page", value: "2")]
                }
                Issue.record("Scope change was allowed")
            } catch ServiceTransportError.pagination {}
            let second = try await session.next(link, pages: &pages) { items in
                items == [URLQueryItem(name: "page", value: "2")]
            }
            try second.requireSuccess()
            return .object(["ok": .bool(first.body == Data("one".utf8) && second.body == Data("two".utf8))])
        case "update":
            guard let value = request.input["value"]?.stringValue, ["saved", "lost"].contains(value),
                  let version = request.input["version"]?.stringValue else { throw ComponentAdapterError.invalid }
            let result = try await session.send(.put(Data(value.utf8)), path: [key],
                                                headers: ["If-Match": version])
            try result.requireSuccess()
            do {
                _ = try await session.send(.put(Data(value.utf8)), path: [key], headers: ["If-Match": version])
                Issue.record("Second mutation was allowed")
            } catch ComponentAdapterError.denied {}
            return .object(["ok": .bool(true)])
        default: throw ComponentAdapterError.denied
        }
    }
}

struct ServiceGatewayTests {
    @Test func approvedDispatchAndDisconnect() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = Process(), pipe = Pipe()
        let script = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/Transport/loopback.py")
        server.executableURL = URL(filePath: "/usr/bin/python3")
        server.arguments = ["-I", script.path, "service"]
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
            try await ServiceHost.execute($0, adapters: [SyntheticService.self], transport: transport)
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
        let names = ["read", "update", "downgrade", "forbidden", "undeclared"]
        let descriptors = names.map { name in
            let action = name == "update" ? "update" : "read"
            return #"""
            {"id":"\#(name)","name":"Test","effects":["\#(action)","outbound"],"availability":["view"],
             "connection":"main","resources":["item"],"input":{"type":"object","additionalProperties":true},
             "output":{"type":"object","properties":{"ok":{"type":"boolean"}},"required":["ok"]},
             "execution":{"adapter":"host","capability":"service","action":"\#(action)","version":1,"profile":{"id":"test"}}}
            """#
        }
        let body = #"""
        {"connections":[{"id":"main","origin":"https://origin.test"}],"resources":[{"id":"item"}],
         "operations":[\#(descriptors.joined(separator:","))]}
        """#
        let view = #"""
        {"title":"Panel","dataSources":[{"id":"read","operation":"read"},{"id":"downgrade","operation":"downgrade"},
          {"id":"forbidden","operation":"forbidden"},{"id":"undeclared","operation":"undeclared"}],
         "actions":[{"id":"save","operation":"update"}],"layout":[{"type":"button","action":"save"}]}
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
        let connected = try await manage("connect", [
            "installation":.id(installation),"entry":.string("source"),"origin":.string("https://origin.test"),
            "declaration":.string("main"),"name":.string("Example"),"method":.string("token"),
            "subject":.string("tenant"),"scopes":.array([.string("read"),.string("update")]),"secret":.string("fixture")])
        let id = try connected.identifier("connection")
        let page = try await service.store.update { state in
            try state.saveBinding(.object(["installation":.id(installation),"area":.id(area.id),"kind":.string("connector"),
                "entry":.string("source"),"resources":.array([.string("a")]), "connection":.id(id),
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
                "requestID":.id(key),"readOnly":.bool(!["approve","update"].contains(name)),
                "input":.object(input)]),device:remote.id,delivery:delivery)
        }
        let calls = root.appending(path: "calls")
        for op in ["downgrade", "forbidden", "undeclared"] {
            await #expect(throws: ComponentAdapterError.self) { try await call(op) }
        }
        await #expect(throws: ComponentAdapterError.denied) { try await call("read", ["url":.string("bad")]) }
        await #expect(throws: ComponentAdapterError.denied) { try await call("read", ["resource":.string("b")]) }
        let change: [String:CJ] = ["value":.string("saved"), "version":.string("\"before\"")]
        let deny = UUID()
        #expect(try await call("update", change, key:deny)["status"] == .string("waiting"))
        #expect(try await call("approve", key:deny, allow:false)["status"] == .string("denied"))
        #expect(!FileManager.default.fileExists(atPath:calls.path))
        #expect(try await call("read")["data"]?["ok"] == .bool(true))
        let streamed = try await call("read", ["version": .string(#""before""#)])
        #expect(streamed["data"]?["ok"] == .bool(true))
        await #expect(throws: ComponentAdapterError.conflict) {
            try await call("read", ["version": .string(#""changed""#)])
        }
        let success = UUID()
        let review = try await call("update", change, key:success)
        #expect(review["review"]?["target"]?.text.contains("https://origin.test") == true)
        #expect(review["review"]?["arguments"]?.text.contains("before") == true)
        #expect(try await call("approve", key:success)["status"] == .string("ok"))
        #expect(try Data(contentsOf: root.appending(path:"stored")) == Data("saved".utf8))
        let conflict = UUID()
        #expect(try await call("update", ["value":.string("saved"),"version":.string("\"old\"")],
                               key:conflict)["status"] == .string("waiting"))
        await #expect(throws: ComponentAdapterError.conflict) { try await call("approve", key:conflict) }
        let lost = UUID()
        let proposal: [String:CJ] = ["value":.string("lost"),"version":.string("\"before\"")]
        #expect(try await call("update", proposal, key:lost)["status"] == .string("waiting"))
        await #expect(throws: ComponentAdapterError.unknown) { try await call("approve", key:lost) }
        #expect(try Data(contentsOf: root.appending(path:"stored")) == Data("lost".utf8))
        #expect(try await call("update", proposal, key:lost)["status"] == .string("unknown"))
        let receipts = await service.store.snapshot().components.receipts
        #expect(receipts[conflict]?["status"] == .string("failed"))
        #expect(receipts[lost]?["status"] == .string("unknown"))
        #expect(receipts[success]?["status"] == .string("ok"))
        let stale = UUID()
        #expect(try await call("update", change, key:stale)["status"] == .string("waiting"))
        _ = try await manage("disconnect", ["connection":.id(id)])
        await #expect(throws: (any Error).self) { try await call("approve", key:stale) }
        #expect(try String(contentsOf: calls, encoding: .utf8) == "GET\nGET\nGET\nGET\nGET\nPUT\nPUT\nPUT\n")
    }
}
#endif
