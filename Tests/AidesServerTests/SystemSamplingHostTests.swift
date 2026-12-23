#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

private struct MonitorFixture: Sendable {
    let service: AidesService
    let owner = PairedDevice(name:"Same name")
    let peer = PairedDevice(name:"Same name")
    let grant = UUID()
    let page: ComponentBinding
    let widget: ComponentBinding
    let selector: SystemSelection
    let connector: ComponentBinding

    init(_ root: URL, remote:Bool = false) async throws {
        let host = try Host(environment:["AIDES_DATA_DIR":root.path])
        service = try await AidesService(host:host)
        let manifest = #"""
        {"id":"demo","name":"Demo","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
         "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}],
         "views":[{"id":"panel","name":"Panel","entry":"views/panel.json","requires":["connector:source"]}],
         "widgets":[{"id":"small","name":"Small","entry":"widgets/small.json","requires":["connector:source"]}]}
        """#
        let spec = #"""
        {"resources":[{"id":"startup","type":"device"}],"operations":[
          {"id":"sample","name":"Sample","effects":["read"],"availability":["view","widget","agent"],
           "resources":["startup"],"input":{"type":"object","additionalProperties":true},
           "output":{"type":"object","additionalProperties":true},
           "execution":{"adapter":"host","capability":"system","action":"sample","version":1}}]}
        """#
        let panel = #"""
        {"title":"Panel","dataSources":[{"id":"stats","operation":"sample"}],"layout":[{"type":"text","text":"Panel"}]}
        """#
        let archive = LocalImport(source:"test",files:["component.json":Data(manifest.utf8),
            "connector/source.json":Data(spec.utf8),"views/panel.json":Data(panel.utf8),"widgets/small.json":Data(panel.utf8)])
        let registry = ComponentRegistry(workspace:host.directory)
        selector = SystemSelection(device:remote ? peer.id : owner.id,grant:grant,cloud:false)
        (connector,page,widget) = try await service.store.update { [owner,peer,selector] state in
            state.app.devices += [owner,peer]
            var board = DeviceBoard()
            board.host = owner.id
            board.profiles = [owner,peer].map {
                var profile = DeviceProfile($0.id,alias:"SECRET",enabled:false)
                profile.systemGrant = $0.id == selector.device ? selector.grant : UUID()
                profile.verifiedHost = $0.id == owner.id
                return profile
            }
            state.devices = board
            let area = Area(name:"Area",icon:.book,sortOrder:0)
            state.app.areas.append(area)
            try registry.install(archive,state:&state)
            let id = try #require(state.installed?.keys.first)
            try state.saveBinding(.object(["installation":.string(id),"area":.id(area.id),"kind":.string("connector"),
                "entry":.string("source"),"operations":.array([.string("sample")]),
                "resources":.array([.string(selector.selector)])]),registry:registry)
            let connector = try #require(state.bindings?.last)
            func bind(_ kind:String, _ entry:String) throws -> ComponentBinding {
                try state.saveBinding(.object(["installation":.string(id),"area":.id(area.id),"kind":.string(kind),
                    "entry":.string(entry),"connector":.id(connector.id)]),registry:registry)
                return try #require(state.bindings?.last)
            }
            let view = try bind("view","panel")
            return (connector,view,try bind("widget","small"))
        }
    }

    func call(_ input:CJ = .object([:]), small:Bool = false, sender:UUID? = nil,
              readOnly:Bool = true, delivery:ComponentDelivery = .init()) async throws -> CJ {
        let page = small ? widget : self.page
        let response = try await service.invokePage(.object(["action":.string("invoke"),
            "hostCapabilities":HostCapability.advertisement,"binding":.id(page.id),"version":.int(page.version),
            "area":.id(page.area),"operation":.string("sample"),"requestID":.id(UUID()),"readOnly":.bool(readOnly),
            "input":input]),device:sender ?? peer.id,delivery:delivery)
        return try #require(response["data"])
    }
}

struct SystemSamplingHostTests {
    @Test func gatewayOnlyExposesAggregateRowsAndIsolatesHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await MonitorFixture(root)
        let first = try await f.call()
        let row = try #require(first["items"]?.list.first)
        #expect(row["cpuStatus"] == .string("collecting"))
        #expect(row["device"] == .string("host"))
        #expect(row["volumeAvailableBytes"]?.intValue != nil)
        let bytes = try JSONEncoder().encode(first)
        let text = String(decoding:bytes,as:UTF8.self)
        for value in [f.owner.id.uuidString,f.peer.id.uuidString,f.grant.uuidString,"SECRET","Same name","/System","process"] {
            #expect(!text.contains(value))
        }
        try await Task.sleep(for:.milliseconds(1100))
        let second = try await f.call()
        #expect(second["items"]?.list.count == 2)
        #expect(second["items"]?.list.first?["cpuStatus"] == .string("ready"))
        #expect(try await f.call(small:true)["items"]?.list.count == 1)
        #expect(try await f.call(sender:f.owner.id)["items"]?.list.count == 1)
        try await f.service.store.update { state in
            state.components.widgetLayout = [f.widget.id:.object(["hidden":.bool(true)])]
        }
        await #expect(throws:ComponentAdapterError.denied) { try await f.call(small:true) }
    }

    @Test func noImplicitTargetNoArbitraryVolumeNoCloudWithoutConsent() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await MonitorFixture(root)
        let state = await f.service.store.snapshot()
        let settings = try #require(state.components.settings[f.connector.id])
        #expect(throws:ComponentAdapterError.denied) {
            try SystemSamplingHost.selection(settings,state:state,cloud:true)
        }
        #expect(throws:ComponentAdapterError.denied) {
            try SystemSamplingHost.selection(settings,state:state,target:f.peer.id)
        }
        let cloud = SystemSelection(device:f.owner.id,grant:f.grant,cloud:true)
        #expect(try SystemSamplingHost.selection(.object(["resources":.array([.string(cloud.selector)])]),
            state:state,cloud:true,target:f.owner.id) == cloud)
        await #expect(throws:ComponentAdapterError.denied) { try await f.call(.object(["path":.string("/")])) }
        await #expect(throws:ComponentAdapterError.denied) { try await f.call(.object(["device":.id(f.peer.id)])) }
        await #expect(throws:ComponentAdapterError.denied) { try await f.call(readOnly:false) }
        try await f.service.store.update { $0.devices?.profiles[0].lastSeen = .distantPast }
        await #expect(throws:ComponentAdapterError.unavailable) { try await f.call() }
        try await f.service.store.update { $0.devices?.profiles[0].systemGrant = UUID() }
        await #expect(throws:ComponentAdapterError.denied) { try await f.call() }
    }
}
#endif
