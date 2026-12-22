#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ContentGatewayTests {
    @Test func explicitBodyOnlyAndNoLateDelivery() async throws {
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
        let connector = #"""
        {"operations":[
        {"id":"render","name":"Read","effects":["read"],"availability":["view"],
         "input":{"type":"object","additionalProperties":true},
         "output":{"type":"object","properties":{"contentPreview":{"type":"object","additionalProperties":true}}},
         "execution":{"adapter":"host","capability":"content","action":"render","version":1}},
        {"id":"message","name":"Message","effects":["read","outbound"],"availability":["view"],
         "input":{"type":"object","additionalProperties":true},
         "output":{"type":"object","properties":{"contentPreview":{"type":"object","additionalProperties":true}}},
         "execution":{"adapter":"host","capability":"service","action":"read","version":1,"profile":{"id":"demo"}}}]}
        """#
        let view = #"""
        {"title":"Panel","dataSources":[{"id":"automatic","operation":"render"},{"id":"inbox","operation":"message"}],
         "actions":[{"id":"show","operation":"render"},{"id":"fetch","operation":"message"}],
         "layout":[{"type":"button","action":"show"},{"type":"button","action":"fetch"}]}
        """#
        let archive = LocalImport(source:"test",files:["component.json":Data(manifest.utf8),
            "connector/source.json":Data(connector.utf8),"views/panel.json":Data(view.utf8)])
        let area = Area(name:"Area",icon:.book,sortOrder:0)
        let owner = PairedDevice(name:"Host"), remote = PairedDevice(name:"Reader")
        let page = try await service.store.update { state in
            state.app.devices += [owner,remote]
            state.devices = DeviceBoard()
            state.devices?.host = owner.id
            state.app.areas.append(area)
            try registry.install(archive,state:&state)
            let key = try #require(state.installed?.keys.first)
            try state.saveBinding(.object(["installation":.string(key),"area":.id(area.id),"kind":.string("connector"),
                "entry":.string("source"),"operations":.array([.string("render"),.string("message")])]),registry:registry)
            let source = try #require(state.bindings?.last)
            try state.saveBinding(.object(["installation":.string(key),"area":.id(area.id),"kind":.string("view"),
                "entry":.string("panel"),"connector":.id(source.id)]),registry:registry)
            return try #require(state.bindings?.last)
        }
        let input = CJ.object(["body":.string("<script>hidden()</script><p>Visible</p>"),
                               "mediaType":.string("text/html"),"source":.string("Article")])
        func call(_ name: String = "render", automatic: Bool = false, delivery: ComponentDelivery = .init(),
                  approval: UUID? = nil, bad: Bool = false) async throws -> CJ {
            let key = approval ?? UUID()
            return try await service.invokePage(.object([
                "action":.string(approval == nil ? "invoke" : "approve"),"approval":.id(key),"allow":.bool(true),
                "hostCapabilities":HostCapability.advertisement,"binding":.id(page.id),"version":.int(page.version),
                "area":.id(area.id),"operation":.string(name),"requestID":.id(key),"readOnly":.bool(automatic),
                "input":bad ? .object(["url":.string("https://example.org")]) : input]),device:remote.id,delivery:delivery)
        }
        let tripwire = ComponentDelivery(testHostHandler:{ _ in
            Issue.record("Automatic preview reached adapter")
            throw ComponentAdapterError.failed
        })
        for op in ["render","message"] {
            await #expect(throws:ComponentAdapterError.denied) { try await call(op,automatic:true,delivery:tripwire) }
        }
        await #expect(throws:ComponentAdapterError.invalid) { try await call(bad:true) }
        let read = try await call()
        #expect(read["data"]?["contentPreview"]?["blocks"] == .array([.object(["text":.string("Visible")])]))
        for caller in ["agent","widget","automation"] {
            let simulated = ComponentDelivery(testHostHandler:{ r in
                try await ContentHost.execute(HostRequest(input:r.input,operation:r.operation,execution:r.execution,
                    settings:r.settings,action:r.action,capability:r.capability,caller:caller,profile:nil,binding:r.binding,
                    device:r.device,id:r.id,target:r.target,directory:nil,host:r.host,store:r.store,selector:nil,
                    localModel:nil,conditional:nil,check:r.check,credential:r.credential))
            })
            await #expect(throws:ComponentAdapterError.denied) { try await call(delivery:simulated) }
        }
        let wait = try await call("message")
        let token = try wait.identifier("approval")
        let demo = ComponentDelivery(testHostHandler:{ request in
            .object(["contentPreview":try await ContentHost.preview(request,source:"Mail",body:Data("Letter".utf8),mediaType:"text/plain")])
        })
        let approved = try await call("message",delivery:demo,approval:token)
        #expect(approved["data"]?["contentPreview"]?["source"] == .string("Mail"))
        let receipt = await service.store.snapshot().components.receipts[token]
        #expect(receipt?["status"] == .string("ok"))
        #expect(receipt?["evidence"] == nil && receipt?["payload"] == nil)
        let revoke = ComponentDelivery(testHostHandler:{ request in
            let result = try await ContentHost.execute(request)
            try await request.store.update { $0.components.settings[request.binding.id] = nil }
            return result
        })
        await #expect(throws:ComponentAdapterError.denied) { try await call(delivery:revoke) }
    }
}
#endif
