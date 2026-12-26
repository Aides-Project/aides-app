#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

extension GroupS16TransportTests {
    /// Exercise the real registered adapter, account vault, page dispatch
    /// and connection revocation. A caller cannot replace the selected ID.
    func pairedRead(_ root: URL, transport: ServiceTransport) async throws {
        let f = try await AccountFixture(root.appending(path: "workspace"))
        let manifest = #"""
        {"id":"sentry","name":"Sentry","schemaVersion":1,"version":"1.0.0","minAidesVersion":"0.8.3",
         "connectors":[{"id":"sentry","name":"Issues","entry":"connector/sentry.json"}],
         "views":[{"id":"errors","name":"Errors","entry":"views/errors.json","requires":["connector:sentry"]}]}
        """#
        let connector = #"""
        {"connections":[{"id":"sentry","origin":"https://sentry.io"}],"resources":[{"id":"project","type":"resource"}],
         "operations":[{"id":"issues","name":"Issues","effects":["read","outbound"],"availability":["view"],
           "resources":["project"],"connection":"sentry",
           "input":{"type":"object","properties":{"resource":{"type":"string","format":"resource"},"version":{"type":"string"}},
                    "required":["resource"],"additionalProperties":false},
           "output":{"type":"object","additionalProperties":true},
           "execution":{"adapter":"host","capability":"service","action":"read","version":1,"profile":{"id":"sentry"}}}]}
        """#
        let view = #"""
        {"title":"Errors","layout":[{"type":"button","action":"issues"}],"actions":[{"id":"issues","operation":"issues","input":{"resource":"12/34/production","version":"1.2.3"}}]}
        """#
        let archive = LocalImport(source: "test", files: ["component.json": Data(manifest.utf8),
            "connector/sentry.json": Data(connector.utf8), "views/errors.json": Data(view.utf8)])
        let registry = ComponentRegistry(workspace: f.service.host.directory, testImports: true)
        let token = UUID()
        try archive.stage(in: f.service.host.directory, id: token)
        let before = await f.service.store.snapshot()
        let install = try await OperationGateway(registry: registry).manage(
            .object(["action": .string("install"), "token": .id(token), "revision": .int(before.contextRevision ?? 0),
                     "hostCapabilities": HostCapability.advertisement]), device: f.owner.id, service: f.service)
        let id = try install.identifier("installation")
        try await f.service.store.update { state in state.components.areaMembers = [f.area.id: [id.uuidString]] }
        let account = try await f.connect(["installation": .id(id), "entry": .string("sentry"),
            "declaration": .string("sentry"), "origin": .string("https://sentry.io"), "subject": .string("12"),
            "secret": .string("synthetic-only"), "scopes": .array([.string("event.read")])])
        let page = try await f.service.store.update { state -> ComponentBinding in
            try state.saveBinding(.object(["installation": .id(id), "area": .id(f.area.id), "kind": .string("connector"),
                "entry": .string("sentry"), "resources": .array([.string(SentrySample.resource)]),
                "connection": .id(account.id), "dataPurposes": .array([.string("display")]),
                "operations": .array([.string("issues")])]), registry: registry, device: f.owner.id)
            let connector = try #require(state.bindings?.last)
            try state.saveBinding(.object(["installation": .id(id), "area": .id(f.area.id), "kind": .string("view"),
                "entry": .string("errors"), "connector": .id(connector.id)]), registry: registry, device: f.owner.id)
            return try #require(state.bindings?.last)
        }
        let delivery = ComponentDelivery(testHostHandler: { try await ServiceHost.execute($0, transport: transport) })
        func invoke(_ selector: String, device: UUID) async throws -> CJ {
            let key = UUID()
            var payload: [String:CJ] = [
                "action": .string("invoke"), "hostCapabilities": HostCapability.advertisement,
                "binding": .id(page.id), "version": .int(page.version), "area": .id(page.area), "operation": .string("issues"),
                "requestID": .id(key), "presentationVersion": .int(4), "readOnly": .bool(false), "source": .string("issues"),
                "input": .object(["resource": .string(selector), "version": .string("1.2.3")])
            ]
            let waiting = try await f.service.invokePage(.object(payload), device: device, delivery: delivery)
            try #require(waiting["status"] == .string("waiting"))
            payload["action"] = .string("approve")
            payload["allow"] = .bool(true)
            payload["approval"] = .id(key)
            let snapshot = await f.service.store.snapshot()
            payload["reviewDigest"] = try snapshot.reviewPage(key, payload: .object(payload), device: device)["reviewDigest"]
            let result = try await f.service.invokePage(.object(payload), device: device, delivery: delivery)
            var state = await f.service.store.snapshot()
            let permit = try #require(state.context.serviceLinks[key])
            #expect(permit.remaining.count == 2)
            let digest = try #require(permit.remaining.first)
            let other = device == f.owner.id ? f.remote.id : f.owner.id
            payload["serviceLink"] = .object(["approval": .id(key), "digest": .string(digest)])
            let open = CJ.object(payload)
            #expect(throws: (any Error).self) { try state.authorizeServiceLink(open, device: other) }
            _ = try state.authorizeServiceLink(open, device: device)
            #expect(throws: (any Error).self) { try state.authorizeServiceLink(open, device: device) }
            return result
        }
        for device in [f.owner.id, f.remote.id] {
            let result = try await invoke(SentrySample.resource, device: device)
            #expect(result["data"]?["items"]?.list.count == 2)
            #expect(result["data"]?["items"]?.list.last?["id"] == .string("77"))
        }
        await #expect(throws: (any Error).self) { try await invoke("12/45/production", device: f.remote.id) }
        let disconnected = try await f.manage("disconnect", ["connection": .id(account.id)], as: f.remote.id)
        #expect(disconnected["provider"] == .string("notRequested"))
        #expect(throws: ComponentAdapterError.self) { try f.vault.read(account) }
        await #expect(throws: (any Error).self) { try await invoke(SentrySample.resource, device: f.owner.id) }
    }
}
#endif
