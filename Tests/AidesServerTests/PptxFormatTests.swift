#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

private final class PptxTestBundle {}
private let products = Bundle(for: PptxTestBundle.self).bundleURL.deletingLastPathComponent()
private let available = FileManager.default.isExecutableFile(atPath: products.appending(path: "AidesOffice").path)

struct PptxFormatTests {
    private let handle = CJ.string(String(repeating: "e", count: 64))
    private let create: CJ = .object(["op": .string("add"), "title": .string("Before"),
        "notes": .string("Private"), "chart": .object(["title": .string("Chart"),
        "labels": .array([.string("A"), .string("B")]), "values": .array([.int(1), .int(2)])])])
    private let edit: CJ = .object(["op": .string("text"), "slide": .int(256),
                                   "shape": .int(2), "text": .string("After")])

    private func template() async throws -> FormatInvocation.Output {
        let make = try FormatInvocation(profile: "pptx", action: "transform", input: .object([
            "name": .string("slides.pptx"), "params": .object(["includeNotes": .bool(true), "edits": .array([create])])]))
        return try await make.run([], directory: products, check: {})
    }

    @Test func structuralPreviewOnly() throws {
        let discover = try FormatInvocation(profile: "pptx", action: "inspect",
            input: .object(["params": .object(["discover": .bool(true)])]))
        #expect(discover.registration.actions == ["inspect", "transform"])
        #expect(throws: ComponentAdapterError.unavailable) {
            try FormatInvocation(profile: "pptx", action: "render", input: .object(["name": .string("out.pdf")]))
        }
        #expect(throws: ComponentAdapterError.invalid) {
            try FormatInvocation(profile: "pptx", action: "transform", input: .object(["name": .string("out.pptm")]))
        }
    }

    @Test(.enabled(if: available)) func chartAndNoteScope() async throws {
        let document = try await template()
        #expect(document.result["slides"]?.arrayValue?.first?["notes"] == .string("Private"))
        let read = try FormatInvocation(profile: "pptx", action: "inspect", input: .object(["handle": handle]))
        let projection = try await read.run([document.bytes], directory: products, check: {})
        let slide = try #require(projection.result["slides"]?.arrayValue?.first)
        #expect(slide["notes"] == .string(""))
        #expect(slide["shapes"]?.arrayValue?.last?["text"] == .string("Chart\nA\t1\nB\t2"))
        let update = try FormatInvocation(profile: "pptx", action: "transform", input: .object([
            "name": .string("copy.pptx"), "handle": handle, "params": .object(["edits": .array([
                .object(["op": .string("notes"), "slide": .int(256), "text": .string("Overwrite")])])])]))
        await #expect(throws: ComponentAdapterError.denied) {
            try await update.run([document.bytes], directory: products, check: {})
        }
    }

    @Test(.enabled(if: available)) func discardOnTimeoutOrRevocation() async throws {
        let document = try await template()
        let update = try FormatInvocation(profile: "pptx", action: "transform", input: .object([
            "name": .string("copy.pptx"), "handle": handle, "params": .object(["edits": .array([edit])])]))
        await #expect(throws: ComponentAdapterError.limit) {
            try await update.run([document.bytes], directory: products, timeout: .zero, check: {})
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
            try await update.run([document.bytes], directory: products, check: { try await grant.check() })
        }
        let read = try FormatInvocation(profile: "pptx", action: "inspect", input: .object(["handle": handle]))
        let reopened = try await read.run([document.bytes], directory: products, check: {})
        #expect(reopened.result["slides"]?.arrayValue?.first?["title"] == .string("Before"))
    }
}

extension PptxFormatTests {
    @Test(.enabled(if: available)) func reviewPinsDeckVersion() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "input"), output = root.appending(path: "output")
        let file = folder.appending(path: "template.pptx")
        try LocalImport.makeDirectory(folder)
        try LocalImport.makeDirectory(output)
        let original = try await template()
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
              "action":"\#(name)","version":1,"profile":{"id":"\#(name == "transform" ? "pptx" : name)"}}}
            """#
        }
        let connector = #"""
        {"resources":[{"id":"file","type":"directory"}],"operations":[\#(descriptors.joined(separator: ","))]}
        """#
        let view = #"""
        {"title":"Panel","dataSources":[{"id":"files","operation":"list"},{"id":"build","operation":"transform"}],
         "actions":[{"id":"save","operation":"create"}],"layout":[{"type":"text","text":"Deck"}]}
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
        let reply = try await call("transform", .object(["name": .string("copy.pptx"), "handle": source,
            "params": .object(["edits": .array([edit])])]))
        let staged = try #require(reply["data"]?["file"])
        let first = UUID(), second = UUID()
        for (id, name) in [(first, "saved.pptx"), (second, "stale.pptx")] {
            _ = try await call("create", .object(["handle": staged, "directory": directory, "name": .string(name)]), id)
        }
        _ = try await call("approve", .object([:]), first)
        let saved = try Data(contentsOf: output.appending(path: "saved.pptx"))
        #expect(try Data(contentsOf: file) == original.bytes)
        let inspect = try FormatInvocation(profile: "pptx", action: "inspect", input: .object(["handle": source]))
        let result = try await inspect.run([saved], directory: products, check: {})
        #expect(result.result["slides"]?.arrayValue?.first?["title"] == .string("After"))
        try saved.write(to: file, options: .atomic)
        await #expect(throws: ComponentAdapterError.conflict) {
            try await call("approve", .object([:]), second)
        }
        #expect(!FileManager.default.fileExists(atPath: output.appending(path: "stale.pptx").path))
    }
}
#endif
