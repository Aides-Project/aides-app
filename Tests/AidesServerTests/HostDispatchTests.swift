#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor HostProbe {
    private(set) var calls = [UUID]()
    func run(_ request: HostRequest) async throws -> CJ {
        try await request.check()
        #expect(request.selector == "chosen")
        #expect(request.caller == "view")
        #expect(request.capability == "file")
        #expect(request.profile == "demo")
        #expect(try await request.credential() == nil)
        calls.append(request.id)
        switch request.input["scenario"]?.text {
        case "revoke":
            try await request.store.update { state in
                state.components.settings[request.binding.id] = nil
            }
        case "unknown": throw ComponentAdapterError.unknown
        case "malformed": return .object(["unexpected":.bool(true)])
        default: break
        }
        return .object(["ok":.bool(true)])
    }
}

struct HostDispatchTests {
    @Test func gatewayChecksIdentityApprovalAndDelivery() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let host = try Host(environment:["AIDES_DATA_DIR":root.appending(path:"workspace").path])
        let service = try await AidesService(host:host)
        let registry = ComponentRegistry(workspace:host.directory)
        let manifest = #"""
        {"id":"demo","name":"Demo","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
        "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}],
        "views":[{"id":"panel","name":"Panel","entry":"views/panel.json","requires":["connector:source"]}]}
        """#
        func descriptor(_ action:String) -> String {
            #"""
            {"id":"\#(action)","name":"Test","effects":["\#(action)"],"availability":["view","agent"],
             "resources":["file"],"input":{"type":"object","properties":{"scenario":{"type":"string"},"resource":{"type":"string"}}},
             "output":{"type":"object","properties":{"ok":{"type":"boolean"}},"required":["ok"]},
             "execution":{"adapter":"host","capability":"file","action":"\#(action)","version":1,"profile":{"id":"demo"}}}
            """#
        }
        let connector = #"""
        {"resources":[{"id":"file","type":"directory"}],"operations":[\#(descriptor("read")),\#(descriptor("create"))]}
        """#
        let view = #"""
        {"title":"Panel","dataSources":[{"id":"check","operation":"read"}],
         "actions":[{"id":"save","operation":"create"}],"layout":[{"type":"button","action":"save"}]}
        """#
        let archive = LocalImport(source:"test",files:["component.json":Data(manifest.utf8),
            "connector/source.json":Data(connector.utf8),"views/panel.json":Data(view.utf8)])
        let area = Area(name:"Area",icon:.book,sortOrder:0)
        let first = PairedDevice(name:"One"), second = PairedDevice(name:"Two")
        let page = try await service.store.update { state in
            state.app.devices += [first,second]
            state.app.areas.append(area)
            try registry.install(archive,state:&state)
            let id = try #require(state.installed?.keys.first)
            try state.saveBinding(.object(["installation":.string(id),"area":.id(area.id),"kind":.string("connector"),
                "entry":.string("source"),"resources":.array([.string("chosen")]),
                "operations":.array([.string("read"),.string("create")])]),registry:registry)
            let source = try #require(state.bindings?.last)
            try state.saveBinding(.object(["installation":.string(id),"area":.id(area.id),"kind":.string("view"),
                "entry":.string("panel"),"connector":.id(source.id)]),registry:registry)
            return try #require(state.bindings?.last)
        }
        let snapshot = await service.store.snapshot()
        let old = try snapshot.componentCatalog(.object([:]))
        #expect(old["installations"]?.list.first?["upgradeClient"] == .bool(true))
        let catalog = try snapshot.componentCatalog(.object(["hostCapabilities":HostCapability.advertisement]))
        #expect(catalog["installations"]?.list.first?["incompatible"] == .bool(false))
        #expect(catalog["installations"]?.list.first?["hostRequirements"] == .object(["file":.int(1)]))
        let gateway = OperationGateway(registry:registry)
        for action in ["page","invoke","approve"] {
            for advertised in [CJ.null,.object(["file":.int(2)]),.object(["format":.int(1)])] {
                let payload = CJ.object(["binding":.id(page.id),"version":.int(page.version),"area":.id(area.id),
                                         "action":.string(action),"hostCapabilities":advertised])
                await #expect(throws:StorageError.self) {
                    try await gateway.manage(payload,device:first.id,service:service)
                }
            }
        }
        let probe = HostProbe()
        let delivery = ComponentDelivery(testHostHandler:{ try await probe.run($0) })
        func call(_ action:String, _ scenario:String = "", id:UUID = UUID(), device:UUID? = nil,
                  readOnly:Bool? = nil, resource:String = "chosen", allow:Bool = true) async throws -> CJ {
            try await service.invokePage(.object(["action":.string(action == "approve" ? "approve" : "invoke"),
                "hostCapabilities":HostCapability.advertisement,"binding":.id(page.id),"version":.int(page.version),
                "area":.id(area.id),"operation":.string(action),"approval":.id(id),"allow":.bool(allow),
                "requestID":.id(id),"readOnly":.bool(readOnly ?? (action == "read")),
                "input":.object(["scenario":.string(scenario),"resource":.string(resource)])]),
                device:device ?? first.id,delivery:delivery)
        }
        await #expect(throws:(any Error).self) { try await call("create",readOnly:true) }
        await #expect(throws:(any Error).self) { try await call("read",resource:"forged") }
        let denied = UUID()
        #expect(try await call("create",id:denied)["status"] == .string("waiting"))
        await #expect(throws:(any Error).self) { try await call("approve",id:denied,device:second.id) }
        #expect(try await call("approve",id:denied,allow:false)["status"] == .string("denied"))
        #expect(await probe.calls.isEmpty)
        let read = UUID(), write = UUID()
        #expect(try await call("read",id:read)["data"]?["ok"] == .bool(true))
        #expect(try await call("create",id:write)["review"]?["target"]?.text.contains("file · create") == true)
        #expect(try await call("approve",id:write)["status"] == .string("ok"))
        await #expect(throws:(any Error).self) { try await call("approve",id:write) }
        let lost = UUID()
        #expect(try await call("create","unknown",id:lost)["status"] == .string("waiting"))
        await #expect(throws:ComponentAdapterError.unknown) { try await call("approve",id:lost) }
        #expect(try await call("create","unknown",id:lost)["status"] == .string("unknown"))
        #expect(await probe.calls == [read,write,lost])
        let stale = UUID()
        #expect(try await call("create",id:stale)["status"] == .string("waiting"))
        try await service.store.update { state in state.installed?[page.component]?.digest = "changed" }
        await #expect(throws:(any Error).self) { try await call("approve",id:stale) }
        #expect(await probe.calls == [read,write,lost])
        await #expect(throws:StorageError.self) { try await call("read","malformed") }
        await #expect(throws:(any Error).self) { try await call("read","revoke") }
        await #expect(throws:(any Error).self) { try await call("read") }
        #expect(await probe.calls.count == 5)
    }
}
#endif
