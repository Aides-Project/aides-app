#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct WebDAVTests {
    @Test func isolatedWorkspace() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = Process(), pipe = Pipe()
        let script = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/Transport/webdav.py")
        server.executableURL = URL(filePath: "/usr/bin/python3")
        server.arguments = ["-I", script.path]
        server.currentDirectoryURL = root
        server.standardOutput = pipe
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { stopLoopbackServer(server) }
        let line = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in: .whitespacesAndNewlines)))
        let anchor = try Data(contentsOf: root.appending(path: "ca.der"))
        let transport = ServiceTransport(loopbackTestAnchor: anchor, port: port)
        let delivery = ComponentDelivery(testHostHandler: {
            if $0.capability == "sync" { return try await SyncHost.execute($0, transport:transport) }
            return try await ServiceHost.execute($0, transport: transport)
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
        let routes = WebDAVService.routes
        let names = routes.map(\.operation)
        let descriptors = routes.map { route in
            let action = route.action
            if action == "refresh" {
                return #"""
                {"id":"refresh","name":"Sync","effects":["read","outbound"],"availability":["automation"],
                 "connection":"webdav","resources":["item"],"input":{"type":"object","additionalProperties":true},
                 "output":{"type":"object","additionalProperties":true},
                 "execution":{"adapter":"host","capability":"sync","action":"refresh","version":1,"profile":{"id":"webdav"}}}
                """#
            }
            return #"""
            {"id":"\#(route.operation)","name":"Test","effects":["\#(action)","outbound"],"availability":["view"],
             "connection":"webdav","resources":["item"],"input":{"type":"object","additionalProperties":true},
             "output":{"type":"object","additionalProperties":true},
             "execution":{"adapter":"host","capability":"service","action":"\#(action)","version":1,"profile":{"id":"webdav"}}}
            """#
        }
        let body = #"""
        {"connections":[{"id":"webdav","origin":"https://webdav.invalid"}],"resources":[{"id":"item"}],
         "operations":[\#(descriptors.joined(separator:","))]}
        """#
        let sources = routes.filter { $0.action == "read" }.map { #"{"id":"\#($0.operation)","operation":"\#($0.operation)"}"# }
        let actions = routes.filter { !["read","refresh"].contains($0.action) }.map { #"{"id":"\#($0.operation)","operation":"\#($0.operation)"}"# }
        let view = #"""
        {"title":"Panel","dataSources":[\#(sources.joined(separator:","))],"actions":[\#(actions.joined(separator:","))],
         "layout":[{"type":"text","text":"WebDAV"}]}
        """#
        let path = ProcessInfo.processInfo.environment["AIDES_TEST_WEBDAV_ARCHIVE"]
        let archive: LocalImport
        if let path { archive = try ComponentArchive.unpack(Data(contentsOf:URL(filePath:path))) }
        else {
            archive = LocalImport(source:"test",files:["component.json":Data(manifest.utf8),
                "connector/source.json":Data(body.utf8),"views/panel.json":Data(view.utf8)])
        }
        let entry = path == nil ? "source" : "webdav"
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
        let endpoint = "https://origin.test:8443/remote.php/dav/files/test/Work%20Space/"
        func connect(_ url: String, scopes: [String] = ["dav.list"]) async throws -> UUID {
            let connected = try await manage("connect", [
                "installation":.id(installation),"entry":.string(entry),"origin":.string(WebDAVService.origin),
                "declaration":.string("webdav"),"name":.string("Fixture"),"method":.string("appPassword"),
                "subject":.string("test"),"scopes":.array(scopes.map(CJ.string)),"secret":.string("fixture"),
                "endpoint":.string(url)])
            return try connected.identifier("connection")
        }
        for bad in ["http://origin.test","https://127.0.0.1","https://192.168.254.253",
                    "https://webdav.invalid",endpoint + "%2e%2e"] {
            await #expect(throws: (any Error).self) { try await connect(bad) }
        }
        let id = try await connect(endpoint, scopes:Array(Set(routes.flatMap(\.scopes))))
        let pages = try await service.store.update { state -> [ComponentBinding] in
            try state.saveBinding(.object(["installation":.id(installation),"area":.id(area.id),"kind":.string("connector"),
                "entry":.string(entry),"resources":.array([.string("dav")]),"connection":.id(id),
                "operations":.array(names.map(CJ.string))]),registry:registry)
            let source = try #require(state.bindings?.last)
            let views = try #require(state.installed?[installation.uuidString]?.manifest.views)
            return try views.map { panel in
                try state.saveBinding(.object(["installation":.id(installation),"area":.id(area.id),"kind":.string("view"),
                    "entry":.string(panel.id),"connector":.id(source.id)]),registry:registry)
                return try #require(state.bindings?.last)
            }
        }
        func call(_ name: String, _ input: [String:CJ] = [:], key: UUID = UUID(), allow: Bool = true) async throws -> CJ {
            let state = await service.store.snapshot()
            let page: ComponentBinding
            if name == "approve" {
                let pageID = state.components.receipts[key]?["page"]?.uuid
                page = try #require(pages.first { $0.id == pageID })
            } else {
                page = try #require(pages.first { page in
                    let definition = state.installed?[page.component]?.definition(page)
                    return ["actions","dataSources"].contains { field in
                        definition?[field]?.list.contains { $0["operation"] == .string(name) } == true
                    }
                })
            }
            let auto = state.installed?[page.component]?.definition(page)?["dataSources"]?.list.contains {
                $0["operation"] == .string(name)
            } == true
            let reply = try await service.invokePage(.object(["action":.string(name == "approve" ? "approve" : "invoke"),
                "hostCapabilities":HostCapability.advertisement,"binding":.id(page.id),"version":.int(page.version),
                "area":.id(area.id),"operation":.string(name),"approval":.id(key),"allow":.bool(allow),
                "requestID":.id(key),"presentationVersion":.int(4),"readOnly":.bool(auto),
                "input":.object(input)]),device:remote.id,delivery:delivery)
            if reply["status"] == .string("waiting"), routes.contains(where: { $0.operation == name && $0.action == "read" }) {
                return try await call("approve",key:key)
            }
            return reply
        }
        let calls = root.appending(path:"calls")
        for input in [["path":"../private"],["path":"https://elsewhere.test/"],["resource":"other"],["depth":"infinity"]] {
            await #expect(throws:(any Error).self) { try await call("browse",input.mapValues(CJ.string)) }
        }
        #expect(!FileManager.default.fileExists(atPath:calls.path))
        let methods = try await call("capabilities")
        #expect(methods["data"]?["methods"] == .string("PROPFIND, GET, PUT, MKCOL, MOVE, COPY"))
        let listing = try await call("browse", ["path":.string("")])
        #expect(listing["data"]?["items"]?.list.count == 2)
        let nested = try await call("browse", ["path":.string("子目录")])
        #expect(nested["data"]?["status"] == .string("partial"))
        #expect(nested["data"]?["items"]?.list.contains { $0["code"] == .int(403) } == true)
        let item = try await call("inspect", ["path":.string("子目录/图 100%.txt")])
        #expect(item["data"]?["items"]?.list.first?["etag"] == .string("\"version-1\""))
        #expect(try await call("browse", ["path":.string("busy")])["data"]?["retryAfter"] == .int(17))
        #expect(try await call("browse", ["path":.string("forbidden")])["data"]?["status"] == .string("restricted"))
        await #expect(throws:(any Error).self) { try await call("browse", ["path":.string("redirect")]) }
        await #expect(throws:(any Error).self) { try await call("browse", ["path":.string("malice")]) }
        #expect(!FileManager.default.fileExists(atPath:root.appending(path:"leak").path))
    }
}
#endif
