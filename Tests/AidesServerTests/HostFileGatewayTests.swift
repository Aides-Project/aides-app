#if DEBUG
import AidesCore
import Foundation
import Testing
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
        {"id":"demo","name":"Demo","schemaVersion":1,"minAidesVersion":"0.9.0","version":"1.0.0",
        "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}],
        "views":[{"id":"panel","name":"Panel","entry":"views/panel.json","requires":["connector:source"]}]}
        """#
        func descriptor(_ action:String) -> String {
            #"""
            {"id":"\#(action)","name":"Test","effects":["read"],"availability":["view"],
             "resources":["file"],"input":{"type":"object","properties":{"handle":{"type":"string"}}},
             "output":{"type":"object","additionalProperties":true},
             "execution":{"adapter":"host","capability":"file","action":"\#(action)","version":1}}
            """#
        }
        let connector = #"""
        {"resources":[{"id":"file","type":"directory"}],"operations":[\#(descriptor("list")),\#(descriptor("read"))]}
        """#
        let view = #"""
        {"title":"Panel","dataSources":[{"id":"files","operation":"list"},{"id":"info","operation":"read"}],
         "actions":[],"layout":[{"type":"text","text":"Files"}]}
        """#
        let archive = LocalImport(source:"test",files:["component.json":Data(manifest.utf8),
            "connector/source.json":Data(connector.utf8),"views/panel.json":Data(view.utf8)])
        let area = Area(name:"Area",icon:.book,sortOrder:0)
        let first = PairedDevice(name:"One"), second = PairedDevice(name:"Two")
        let page = try await service.store.update { state in
            state.app.devices += [first,second]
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
                "fileTokens":.object(["source":try stage(folder, ["list","read"]), "output":try stage(output, ["create"])]),
                "operations":.array([.string("read"),.string("list")])]),registry:registry)
            let source = try #require(state.bindings?.last)
            try state.saveBinding(.object(["installation":.string(id),"area":.id(area.id),"kind":.string("view"),
                "entry":.string("panel"),"connector":.id(source.id)]),registry:registry)
            return try #require(state.bindings?.last)
        }
        func call(_ name: String, _ input: CJ = .object([:]), device: UUID? = nil) async throws -> CJ {
            try await service.invokePage(.object(["action":.string("invoke"),"hostCapabilities":HostCapability.advertisement,
                "binding":.id(page.id),"version":.int(page.version),"area":.id(area.id),"operation":.string(name),
                "requestID":.id(UUID()), "readOnly":.bool(true),"input":input]),device:device ?? second.id)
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
        try bytes.write(to: original, options: .atomic)
        await #expect(throws: (any Error).self) { try await call("read", input) }
        try await service.store.update { state in state.devices?.host = nil }
        await #expect(throws: (any Error).self) { try await call("list") }
    }
}
#endif
