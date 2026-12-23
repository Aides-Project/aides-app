#if DEBUG
import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct HostFileGatewayTests {
    @Test func isolatedHostIssuesDeviceScopedFileHandles() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let host = try Host(environment:["AIDES_DATA_DIR":root.appending(path:"workspace").path])
        let service = try await AidesService(host:host)
        let registry = ComponentRegistry(workspace:host.directory)
        let folder = root.appending(path:"folder"), output = root.appending(path:"output")
        try LocalImport.makeDirectory(folder)
        try LocalImport.makeDirectory(output)
        try LocalImport.makeDirectory(registry.data)
        let original = folder.appending(path:"a.bin")
        let bytes = Data(repeating: 0xfe, count: 900_001)
        try bytes.write(to: original)
        try FileManager.default.createSymbolicLink(at: folder.appending(path:"alias"), withDestinationURL: original)
        let manifest = #"""
        {"id":"demo","name":"Demo","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
        "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}],
        "views":[{"id":"panel","name":"Panel","entry":"views/panel.json","requires":["connector:source"]}]}
        """#
        func descriptor(_ action:String) -> String {
            #"""
            {"id":"\#(action)","name":"Test","effects":["read"],"availability":["view"],
             "resources":["file"],"input":{"type":"object","properties":{"handle":{"type":"string"},"transfer":{"type":"boolean"}}},
             "output":{"type":"object","additionalProperties":true},
             "execution":{"adapter":"host","capability":"file","action":"\#(action)","version":1}}
            """#
        }
        let connector = #"""
        {"resources":[{"id":"file","type":"directory"}],"operations":[\#(descriptor("list")),\#(descriptor("read")),\#(descriptor("preview"))]}
        """#
        let view = #"""
        {"title":"Panel","dataSources":[{"id":"files","operation":"list"},{"id":"info","operation":"read"}],
         "actions":[{"id":"open","operation":"preview"},{"id":"receive","operation":"read","input":{"transfer":true}}],"layout":[{"type":"text","text":"Files"}]}
        """#
        let archive = LocalImport(source:"test",files:["component.json":Data(manifest.utf8),
            "connector/source.json":Data(connector.utf8),"views/panel.json":Data(view.utf8)])
        let area = Area(name:"Area",icon:.book,sortOrder:0)
        let first = PairedDevice(name:"One"), second = PairedDevice(name:"Two")
        let auth = Host.token(), otherAuth = Host.token()
        let page = try await service.store.update { state in
            state.app.devices += [first,second]
            state.tokenOwners[Host.digest(auth)] = second.id
            state.tokenOwners[Host.digest(otherAuth)] = first.id
            var devices = DeviceBoard()
            devices.host = first.id
            state.devices = devices
            state.app.areas.append(area)
            try registry.install(archive,state:&state)
            let id = try #require(state.installed?.keys.first)
            func stage(_ root: URL, _ actions: Set<String>) throws -> CJ {
                let grant = ComponentFileGrant(pin: try ComponentFilePin.choose(root, directory: true), actions: actions,
                    resource: "file", installation: id, area: area.id, entry: "source", binding: nil)
                let token = UUID()
                try JSONEncoder().encode(grant).write(to: registry.data.appending(path: token.uuidString + ".file-grant"))
                return .id(token)
            }
            try state.saveBinding(.object(["installation":.string(id),"area":.id(area.id),"kind":.string("connector"),
                "entry":.string("source"),"resources":.array([.string("file")]),
                "fileTokens":.object(["source":try stage(folder, ["list","read","transfer"]), "output":try stage(output, ["create"])]),
                "operations":.array([.string("read"),.string("list"),.string("preview")])]),registry:registry)
            let source = try #require(state.bindings?.last)
            try state.saveBinding(.object(["installation":.string(id),"area":.id(area.id),"kind":.string("view"),
                "entry":.string("panel"),"connector":.id(source.id)]),registry:registry)
            return try #require(state.bindings?.last)
        }
        func call(_ name: String, _ input: CJ = .object([:]), device: UUID? = nil, receive: Bool = false) async throws -> CJ {
            try await service.invokePage(.object(["action":.string("invoke"),"hostCapabilities":HostCapability.advertisement,
                "binding":.id(page.id),"version":.int(page.version),"area":.id(area.id),"operation":.string(name),
                "requestID":.id(UUID()), "source":.string(receive ? "receive" : "info"),"readOnly":.bool(!receive && name != "preview"),"input":input]),device:device ?? second.id)
        }
        let listing = try await call("list")
        let rows = try #require(listing["data"]?["items"]?.list)
        #expect(rows.count == 1)
        #expect(listing["data"]?["directory"]?.text.count == 64)
        let handle = try #require(rows.first?["handle"])
        let input = CJ.object(["handle":handle])
        let read = try await call("read", input)
        #expect(read["data"]?["digest"] == .string(ComponentAdapterHost.digest(bytes)))
        #expect(try JSONEncoder().encode(read).count < 4096)
        await #expect(throws: (any Error).self) { try await call("read", input, device: first.id) }
        await #expect(throws: (any Error).self) { try await call("read", .object(["handle":.string("a.bin")])) }
        await #expect(throws:(any Error).self) { try await call("preview", input) }
        let textURL = folder.appending(path:"data.csv")
        let sample = Data("001,你好\n002,world".utf8)
        try sample.write(to:textURL)
        let files = try await call("list")
        let selected = try #require(files["data"]?["items"]?.list.first { $0["name"] == .string("data.csv") }?["handle"])
        let selection = CJ.object(["handle":selected])
        let display = try await call("preview",selection)
        #expect(display["data"]?["preview"]?["type"] == .string("table"))
        #expect(display["data"]?["preview"]?["rows"]?.list.first == .array([.string("001"),.string("你好")]))
        #expect(display["data"]?["handle"] == nil)
        #expect(display["data"]?["transfer"] == nil)
        await #expect(throws:(any Error).self) { try await call("preview",selection,device:first.id) }
        await #expect(throws:(any Error).self) { try await call("preview",.object(["handle":selected,"transfer":.bool(true)])) }
        try sample.write(to:textURL,options:.atomic)
        await #expect(throws:(any Error).self) { try await call("preview",selection) }
        let download = CJ.object(["handle":handle, "transfer":.bool(true)])
        await #expect(throws:(any Error).self) { try await call("read", download) }
        let transfer = try await call("read", download, receive:true)
        let token = try #require(transfer["data"]?["transfer"])
        let app = try await Application.make(.testing)
        do {
            configureRoutes(app, service: service)
            func post(_ route:String, _ payload:CJ, bearer:String) async throws -> Response {
                let body = ByteBuffer(bytes: try JSONEncoder().encode(payload))
                var headers = HTTPHeaders()
                headers.bearerAuthorization = .init(token: bearer)
                let request = Request(application: app, method: .POST, url: URI(string:"/api/v1/components/" + route),
                                      headers: headers, collectedBody: body, on: app.eventLoopGroup.next())
                return try await app.responder.current.respond(to: request).get()
            }
            func chunk(_ start: Int, _ count: Int, bearer: String) async throws -> Response {
                try await post("file-range", .object(["transfer":token, "offset":.int(start), "count":.int(count)]), bearer:bearer)
            }
            func confirm(_ token:CJ, as bearer:String, host:UUID, digest:String) async throws -> HTTPStatus {
                try await post("file-confirm",.object(["transfer":token,"host":.id(host),"device":.id(second.id),
                    "handle":handle,"name":.string("a.bin"),"size":.int(bytes.count),"digest":.string(digest)]), bearer:bearer).status
            }
            #expect(try await chunk(0, 1, bearer: otherAuth).status == .forbidden)
            #expect(try await chunk(0, 1, bearer: Host.token()).status == .unauthorized)
            #expect(try await chunk(0, 262145, bearer: auth).status == .forbidden)
            #expect(try await chunk(bytes.count, 1, bearer: auth).status == .forbidden)
            var result = Data()
            while result.count < bytes.count {
                let response = try await chunk(result.count, min(262144, bytes.count - result.count), bearer: auth)
                try #require(response.status == .ok)
                let data = try #require(response.body.data)
                try #require(!data.isEmpty)
                #expect(response.headers.first(name: .cacheControl) == "no-store")
                #expect(response.headers.first(name: "X-Aides-SHA256") == ComponentAdapterHost.digest(data))
                result.append(data)
            }
            #expect(result == bytes)
            let digest = ComponentAdapterHost.digest(bytes)
            #expect(try await confirm(token,as:otherAuth,host:first.id,digest:digest) == .forbidden)
            #expect(try await confirm(token,as:auth,host:second.id,digest:digest) == .forbidden)
            #expect(try await confirm(token,as:auth,host:first.id,digest:"wrong") == .forbidden)
            #expect(try await confirm(token,as:auth,host:first.id,digest:digest) == .ok)
            #expect(try await confirm(token,as:auth,host:first.id,digest:digest) == .forbidden)
            #expect(try await chunk(0, 1, bearer:auth).status == .forbidden)
            let fresh = try await call("read", download, receive:true)
            let freshToken = try #require(fresh["data"]?["transfer"])
            try bytes.write(to: original, options: .atomic)
            #expect(try await confirm(freshToken,as:auth,host:first.id,digest:digest) == .forbidden)
            #expect(try await chunk(0, 1, bearer: auth).status == .forbidden)
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
        await #expect(throws: (any Error).self) { try await call("read", input) }
        try await service.store.update { state in state.devices?.host = nil }
        await #expect(throws: (any Error).self) { try await call("list") }
    }
}
#endif
