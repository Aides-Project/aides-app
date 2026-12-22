#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct OCRHostTests {
    @Test func restrictsPixelsProjectionAndLateDelivery() async throws {
        let job = FormatInvocation(ocrHandle: Host.token(), page: 2)
        let raster = try await job.run([ocrFixture()], directory: ocrBin, check: {})
        let malformed = FormatInvocation.Output(result: raster.result, bytes: raster.bytes.dropLast())
        for input in [malformed, .init(result: .object(["page": .int(2), "width": .int(4096),
                                                        "height": .int(409)]), bytes: raster.bytes)] {
            await #expect(throws: ComponentAdapterError.invalid) {
                try await OCRHost.recognize(input, page: 2, check: {})
            }
        }
        await #expect(throws: ComponentAdapterError.invalid) { try await OCRHost.recognize(raster, page: 1, check: {}) }
        await #expect(throws: ComponentAdapterError.limit) {
            try await OCRHost.recognize(raster, page: 2, deadline: .now, check: {})
        }
        actor Lease {
            private var valid = true
            func check() throws {
                guard valid else { throw ComponentAdapterError.denied }
                valid = false
            }
        }
        let lease = Lease()
        await #expect(throws: ComponentAdapterError.denied) {
            try await OCRHost.recognize(raster, page: 2, check: { try await lease.check() })
        }
        #expect(try OCRHost.projection(page: 2, lines: [("A", 0.5), ("B", 1)]) ==
            .object(["page": .int(2), "ocr": .bool(true), "confidence": .number(0.75), "text": .string("A\nB")]))
        #expect(throws: ComponentAdapterError.invalid) { try OCRHost.projection(page: 2, lines: [("A", .nan)]) }
        #expect(throws: ComponentAdapterError.limit) {
            try OCRHost.projection(page: 2, lines: [(String(repeating: "a", count: 65536), 1), ("b", 1)])
        }
        #expect(throws: ComponentAdapterError.limit) {
            try OCRHost.projection(page: 2, lines: Array(repeating: ("x", 1), count: 513))
        }
    }

    @Test func recognizesOnlyExplicitAuthorizedPageAndDropsRevokedResult() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path])
        let service = try await AidesService(host: host)
        let registry = ComponentRegistry(workspace: host.directory)
        let folder = root.appending(path: "fixture")
        try LocalImport.makeDirectory(folder)
        try LocalImport.makeDirectory(registry.data)
        let original = folder.appending(path: "selected.pdf")
        let bytes = try ocrFixture()
        try bytes.write(to: original)
        let manifest = #"""
        {"id":"demo","name":"Demo","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
         "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}],
         "views":[{"id":"panel","name":"Panel","entry":"views/panel.json","requires":["connector:source"]}]}
        """#
        let connector = #"""
        {"resources":[{"id":"file","type":"directory"}],"operations":[
           {"id":"list","name":"List","effects":["read"],"availability":["view"],"resources":["file"],
            "input":{"type":"object"},"output":{"type":"object","additionalProperties":true},
            "execution":{"adapter":"host","capability":"file","action":"list","version":1}},
           {"id":"scan","name":"Scan","effects":["read"],"availability":["view","agent"],"resources":["file"],
            "input":{"type":"object","additionalProperties":true},
            "output":{"type":"object","required":["page","ocr","text","confidence"],
              "properties":{"page":{"type":"integer"},"ocr":{"type":"boolean"},"text":{"type":"string"},
                            "confidence":{"type":"number"}}},
            "execution":{"adapter":"host","capability":"system","action":"ocr","version":1}}
        ]}
        """#
        // Deliberately declare a data source as well. Only the action may run.
        let view = #"""
        {"title":"Panel","dataSources":[{"id":"files","operation":"list"},{"id":"automatic","operation":"scan"}],
         "actions":[{"id":"recognize","operation":"scan"}],"layout":[{"type":"button","action":"recognize"}]}
        """#
        let archive = LocalImport(source: "test", files: ["component.json": Data(manifest.utf8),
            "connector/source.json": Data(connector.utf8), "views/panel.json": Data(view.utf8)])
        let area = Area(name: "Area", icon: .book, sortOrder: 0)
        let first = PairedDevice(name: "Host"), second = PairedDevice(name: "Client")
        let page = try await service.store.update { state in
            state.app.devices += [first, second]
            var devices = DeviceBoard()
            devices.host = first.id
            state.devices = devices
            state.app.areas.append(area)
            try registry.install(archive, state: &state)
            let id = try #require(state.installed?.keys.first)
            let grant = ComponentFileGrant(pin: try ComponentFilePin.choose(folder, directory: true),
                actions: ["list", "read"], resource: "file", installation: id, area: area.id, entry: "source", binding: nil)
            let token = UUID()
            try JSONEncoder().encode(grant).write(to: registry.data.appending(path: token.uuidString + ".file-grant"))
            try state.saveBinding(.object(["installation": .string(id), "area": .id(area.id), "kind": .string("connector"),
                "entry": .string("source"), "resources": .array([.string("file")]),
                "fileTokens": .object(["source": .id(token)]),
                "operations": .array([.string("scan"), .string("list")])]), registry: registry)
            let source = try #require(state.bindings?.last)
            try state.saveBinding(.object(["installation": .string(id), "area": .id(area.id), "kind": .string("view"),
                "entry": .string("panel"), "connector": .id(source.id)]), registry: registry)
            return try #require(state.bindings?.last)
        }
        let capacity = FormatCapacity()
        // Only the caller fields are synthetic in these additional scope
        // probes. The normal View path uses the unmodified gateway request.
        @Sendable func call(_ name: String, _ input: CJ = .object([:]), device: UUID? = nil,
                  automatic: Bool = false, revoke: Bool = false, directory: URL = ocrBin,
                  as caller: String = "view", local: Bool? = nil) async throws -> CJ {
            let delivery = ComponentDelivery(testHostHandler: { original in
                let request = caller == "view" ? original : HostRequest(
                    input: original.input, operation: original.operation, execution: original.execution,
                    settings: original.settings, action: original.action, capability: original.capability,
                    caller: caller, profile: original.profile, binding: original.binding, device: original.device,
                    id: original.id, target: original.target, directory: original.directory, host: original.host,
                    store: original.store, selector: original.selector, localModel: local, conditional: nil,
                    check: original.check, credential: original.credential)
                if request.capability == "file" { return try await FileHost.execute(request) }
                let result = try await OCRHost.execute(request, directory: directory, capacity: capacity)
                if revoke {
                    try await request.store.update { state in state.components.settings[request.binding.id] = nil }
                }
                return result
            })
            return try await service.invokePage(.object(["action": .string("invoke"), "hostCapabilities": HostCapability.advertisement,
                "binding": .id(page.id), "version": .int(page.version), "area": .id(area.id), "operation": .string(name),
                "requestID": .id(UUID()), "readOnly": .bool(name == "list" || automatic), "input": input]),
                device: device ?? second.id, delivery: delivery)
        }
        let handle = try #require(try await call("list")["data"]?["items"]?.list.first?["handle"])
        let selection = CJ.object(["handle": handle, "page": .int(2)])
        try await expectFormatLimit(capacity) { try await call("scan", selection) }
        let answer = try #require(try await call("scan", selection)["data"])
        #expect(answer.objectValue?.count == 4)
        #expect(answer["page"] == .int(2) && answer["ocr"] == .bool(true))
        #expect(answer["text"]?.text.uppercased().contains("REPORT") == true)
        guard case .number(let score) = answer["confidence"] else { throw ComponentAdapterError.invalid }
        #expect(score > 0 && score <= 1)
        let blank = try await call("scan", .object(["handle": handle, "page": .int(3)]))
        #expect(blank["data"] == .object(["page": .int(3), "ocr": .bool(true), "text": .string(""), "confidence": .int(0)]))
        await #expect(throws: ComponentAdapterError.denied) { try await call("scan", selection, automatic: true) }
        await #expect(throws: ComponentAdapterError.denied) { try await call("scan", selection, device: first.id) }
        await #expect(throws: ComponentAdapterError.denied) {
            try await call("scan", .object(["handle": handle, "page": .int(1)]))
        }
        for input: CJ in [.object(["handle": handle]), .object(["handle": handle, "page": .int(501)]),
                          .object(["handle": handle, "page": .number(1.5)]),
                          .object(["handle": handle, "page": .int(2), "path": .string("selected.pdf")])] {
            await #expect(throws: ComponentAdapterError.invalid) { try await call("scan", input) }
        }
        await #expect(throws: ComponentAdapterError.unavailable) { try await call("scan", selection, directory: root) }
        await #expect(throws: ComponentAdapterError.denied) { try await call("scan", selection, as: "widget") }
        await #expect(throws: ComponentAdapterError.denied) {
            try await call("scan", selection, as: "agent", local: true)
        }
        let listed = try await call("list", as: "agent", local: true)
        let agent = try #require(listed["data"]?["items"]?.list.first?["handle"])
        let agentPage = CJ.object(["handle": agent, "page": .int(2)])
        await #expect(throws: ComponentAdapterError.denied) {
            try await call("scan", agentPage, as: "agent", local: false)
        }
        let local = try await call("scan", agentPage, as: "agent", local: true)
        #expect(local["data"]?["text"] == answer["text"])
        #expect(try Data(contentsOf: original) == bytes)
        try bytes.write(to: original, options: .atomic)
        await #expect(throws: ComponentAdapterError.conflict) { try await call("scan", selection) }
        let replacement = try #require(try await call("list")["data"]?["items"]?.list.first?["handle"])
        let latest = CJ.object(["handle": replacement, "page": .int(2)])
        await #expect(throws: ComponentAdapterError.denied) { try await call("scan", latest, revoke: true) }
        await #expect(throws: (any Error).self) { try await call("scan", latest) }
    }
}
#endif
