#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

private final class XlsxTestBundle {}
private let products = Bundle(for: XlsxTestBundle.self).bundleURL.deletingLastPathComponent()
private let available = FileManager.default.isExecutableFile(atPath: products.appending(path: "AidesOffice").path)

struct XlsxFormatTests {
    private let handle = CJ.string(String(repeating: "e", count: 64))

    private func create(_ edits: [CJ], source: Bool = false) throws -> FormatInvocation {
        var input: [String: CJ] = ["name": .string("work.xlsx"), "params": .object(["edits": .array(edits)])]
        if source { input["handle"] = handle }
        return try FormatInvocation(profile: "xlsx", action: "transform", input: .object(input))
    }

    private func set(_ address: String, _ value: CJ, _ type: String = "number") -> CJ {
        .object(["op": .string("set"), "sheet": .string("Sheet1"), "address": .string(address),
                 "value": value, "type": .string(type)])
    }

    @Test func structuralPreviewOnly() throws {
        let discovery = try FormatInvocation(profile: "xlsx", action: "inspect",
            input: .object(["params": .object(["discover": .bool(true)])]))
        #expect(discovery.registration.actions == ["inspect", "transform"])
        #expect(throws: ComponentAdapterError.unavailable) {
            try FormatInvocation(profile: "xlsx", action: "render", input: .object(["name": .string("out.pdf")]))
        }
        #expect(throws: ComponentAdapterError.invalid) {
            try FormatInvocation(profile: "xlsx", action: "transform", input: .object(["name": .string("out.xlsm")]))
        }
    }

    @Test(.enabled(if: available)) func sandboxedTemplateAndSelectedMetric() async throws {
        let new = try create([set("A1", .int(2)), set("A2", .int(3)), set("A3", .string("SUM(A1:A2)"), "formula"),
                              .object(["op": .string("addSheet"), "sheet": .string("消费")])])
        let template = try await new.run([], directory: products, check: {})
        let metric = try FormatInvocation(profile: "xlsx", action: "inspect",
            input: .object(["handle": handle, "params": .object(["range": .string("A3")])]))
        let preview = try await metric.run([template.bytes], directory: products, check: {})
        #expect(preview.result["cells"]?.arrayValue?.first?["value"] == .string("5"))
        let edit = try create([set("A2", .int(7))], source: true)
        let saved = try await edit.run([template.bytes], directory: products, check: {})
        let reopened = try await metric.run([saved.bytes], directory: products, check: {})
        #expect(reopened.result["sheets"] == .array([.string("Sheet1"), .string("消费")]))
        #expect(reopened.result["cells"]?.arrayValue?.count == 1)
        #expect(reopened.result["cells"]?.arrayValue?.first?["value"] == .string("9"))
        #expect(reopened.result["cells"]?.arrayValue?.first?["status"] == .string("calculated"))
        #expect(reopened.result["pending"] == .int(0))
    }

    @Test(.enabled(if: available)) func timeoutAndRevocationDiscardCopy() async throws {
        let new = try create([set("A1", .int(2))])
        let template = try await new.run([], directory: products, check: {})
        let edit = try create([set("A1", .int(4))], source: true)
        await #expect(throws: ComponentAdapterError.limit) {
            try await edit.run([template.bytes], directory: products, timeout: .zero, check: {})
        }
        actor Grant {
            var active = true
            func check() throws {
                guard active else { throw ComponentAdapterError.denied }
                active = false
            }
        }
        let grant = Grant()
        await #expect(throws: ComponentAdapterError.denied) {
            try await edit.run([template.bytes], directory: products, check: { try await grant.check() })
        }
        let read = try FormatInvocation(profile: "xlsx", action: "inspect", input: .object(["handle": handle]))
        let reopened = try await read.run([template.bytes], directory: products, check: {})
        #expect(reopened.result["cells"]?.arrayValue?.first?["value"] == .string("2"))
    }
}

extension XlsxFormatTests {
    @Test(.enabled(if: available)) func reviewPinsWorkbookVersion() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "input"), output = root.appending(path: "output")
        let file = folder.appending(path: "template.xlsx")
        try LocalImport.makeDirectory(folder)
        try LocalImport.makeDirectory(output)
        let original = try await create([set("A1", .int(2))]).run([], directory: products, check: {})
        try original.bytes.write(to: file)

        let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path])
        let service = try await AidesService(host: host)
        let registry = ComponentRegistry(workspace: host.directory)
        try LocalImport.makeDirectory(registry.data)
        let manifest = #"""
        {"id":"demo","name":"Demo","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
         "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}],
         "views":[{"id":"panel","name":"Panel","entry":"views/panel.json","requires":["connector:source"]}]}
        """#
        let operations = ["list", "transform", "create"]
        let descriptors = operations.map { name in
            #"""
            {"id":"\#(name)","name":"Test","effects":["\#(name == "create" ? "create" : "read")"],"availability":["view"],
             "resources":["file"],"input":{"type":"object","additionalProperties":true},
             "output":{"type":"object","additionalProperties":true},
             "execution":{"adapter":"host","capability":"\#(name == "transform" ? "format" : "file")",
              "action":"\#(name)","version":1,"profile":{"id":"\#(name == "transform" ? "xlsx" : name)"}}}
            """#
        }
        let connector = #"""
        {"resources":[{"id":"file","type":"directory"}],"operations":[\#(descriptors.joined(separator: ","))]}
        """#
        let view = #"""
        {"title":"Panel","dataSources":[{"id":"files","operation":"list"},{"id":"build","operation":"transform"}],
         "actions":[{"id":"save","operation":"create"}],"layout":[{"type":"text","text":"Workbook"}]}
        """#
        let archive = LocalImport(source: "test", files: ["component.json": Data(manifest.utf8),
            "connector/source.json": Data(connector.utf8), "views/panel.json": Data(view.utf8)])
        let area = Area(name: "Area", icon: .book, sortOrder: 0)
        let server = PairedDevice(name: "Host"), client = PairedDevice(name: "View")
        let page = try await service.store.update { state in
            state.app.devices += [server, client]
            var devices = DeviceBoard()
            devices.host = server.id
            state.devices = devices
            state.app.areas.append(area)
            try registry.install(archive, state: &state)
            let id = try #require(state.installed?.keys.first)
            func grant(_ url: URL, _ actions: Set<String>) throws -> CJ {
                let pin = try ComponentFilePin.choose(url, directory: true)
                let value = ComponentFileGrant(pin: pin, actions: actions, resource: "file",
                    installation: id, area: area.id, entry: "source", binding: nil)
                let token = UUID()
                try JSONEncoder().encode(value).write(to: registry.data.appending(path: token.uuidString + ".file-grant"))
                return .id(token)
            }
            try state.saveBinding(.object(["installation": .string(id), "area": .id(area.id),
                "kind": .string("connector"), "entry": .string("source"), "resources": .array([.string("file")]),
                "fileTokens": .object(["source": try grant(folder, ["list", "read"]), "output": try grant(output, ["create"])]),
                "operations": .array(operations.map(CJ.string))]), registry: registry)
            let source = try #require(state.bindings?.last)
            try state.saveBinding(.object(["installation": .string(id), "area": .id(area.id), "kind": .string("view"),
                "entry": .string("panel"), "connector": .id(source.id)]), registry: registry)
            return try #require(state.bindings?.last)
        }

        let capacity = FormatCapacity()
        func call(_ name: String, _ input: CJ = .object([:]), _ id: UUID = UUID()) async throws -> CJ {
            let delivery = name == "transform"
                ? ComponentDelivery(testHostHandler: { try await FormatHost.execute($0, directory: products, capacity: capacity) })
                : ComponentDelivery()
            return try await service.invokePage(.object(["action": .string(name == "approve" ? "approve" : "invoke"),
                "hostCapabilities": HostCapability.advertisement, "binding": .id(page.id), "version": .int(page.version),
                "area": .id(page.area), "operation": .string(name), "requestID": .id(id), "approval": .id(id),
                "allow": .bool(true), "readOnly": .bool(["list","transform"].contains(name)), "input": input]),
                device: client.id, delivery: delivery)
        }
        let list = try await call("list")
        let source = try #require(list["data"]?["items"]?.arrayValue?.first?["handle"])
        let directory = try #require(list["data"]?["directory"])
        let reply = try await call("transform", .object(["name": .string("copy.xlsx"), "handle": source,
            "params": .object(["edits": .array([set("A1", .int(7))])])]))
        let staged = try #require(reply["data"]?["file"])
        let first = UUID(), second = UUID()
        for (id, name) in [(first, "saved.xlsx"), (second, "stale.xlsx")] {
            _ = try await call("create", .object(["handle": staged, "directory": directory, "name": .string(name)]), id)
        }
        _ = try await call("approve", .object([:]), first)
        let saved = try Data(contentsOf: output.appending(path: "saved.xlsx"))
        #expect(try Data(contentsOf: file) == original.bytes)
        let inspect = try FormatInvocation(profile: "xlsx", action: "inspect", input: .object(["handle": source]))
        let result = try await inspect.run([saved], directory: products, check: {})
        #expect(result.result["cells"]?.arrayValue?.first?["value"] == .string("7"))
        try saved.write(to: file, options: .atomic)
        await #expect(throws: ComponentAdapterError.conflict) {
            try await call("approve", .object([:]), second)
        }
        #expect(!FileManager.default.fileExists(atPath: output.appending(path: "stale.xlsx").path))
    }
}
#endif
