#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

private final class FormatTestBundle {}
private let workers = Bundle(for:FormatTestBundle.self).bundleURL.deletingLastPathComponent()
private let officeAvailable = FileManager.default.isExecutableFile(atPath:workers.appending(path:"AidesOffice").path)

// Nested acquisitions keep both slots occupied for the entire gateway call,
// without depending on worker startup time or the order of concurrent tests.
func expectFormatLimit(_ capacity: FormatCapacity, operation: @Sendable () async throws -> CJ) async throws {
    _ = try await capacity.withSlot {
        try await capacity.withSlot {
            await #expect(throws: ComponentAdapterError.limit) { try await operation() }
            return .null
        }
    }
}

struct FormatHostTests {
    @Test func registryRejectsUnknownPathsTypesAndMalformedReplies() throws {
        #expect(throws: ComponentAdapterError.unavailable) {
            try FormatInvocation(profile:"unknown",action:"inspect",input:.object([:]))
        }
        let discover = try FormatInvocation(profile:"text",action:"inspect",
                                             input:.object(["params":.object(["discover":.bool(true)])]))
        #expect(discover.discovery)
        #expect(discover.registration.describe(target:UUID(),directory:workers)["available"] == .bool(true))
        #expect(throws: ComponentAdapterError.unavailable) {
            try discover.registration.executable(in:workers.appending(path:"missing"))
        }
        for name in ["../unsafe.txt", "wrong.zip", "/tmp/output.txt"] {
            #expect(throws:ComponentAdapterError.invalid) {
                try FormatInvocation(profile:"text",action:"transform",input:.object(["name":.string(name)]))
            }
        }
        #expect(throws:ComponentAdapterError.invalid) {
            try FormatInvocation(profile:"docx",action:"inspect",input:.object(["path":.string("source.docx")]))
        }
        #expect(throws:ComponentAdapterError.limit) {
            try FormatInvocation(profile:"docx",action:"inspect",input:.object(["attachments":.array(
                Array(repeating:.string(String(repeating:"x",count:64)),count:17))]))
        }
        #expect(throws:ComponentAdapterError.invalid) { try discover.decode(Data([0,0,0,1,123])) }
    }

    @Test func deniesDirectoryNetworkAndChildAccess() async throws {
        let marker = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:marker) }
        let secret = Data("synthetic".utf8)
        try secret.write(to:marker)
        let child = try ComponentProcess(program:FormatRegistration.text.executable(in:workers),
                                         arguments:["--probe",marker.path],formatWorker:true)
        defer { child.finish() }
        let bytes = try await child.receive(line:false)
        #expect(try await child.wait() == 0)
        #expect(bytes == Data("isolated".utf8))
        #expect(try Data(contentsOf:marker) == secret)
    }

    @Test func cancellationTimeoutAndRevocationDiscardResponses() async throws {
        let job = try FormatInvocation(profile:"text",action:"transform",input:.object([
            "name":.string("out.txt"),"params":.object(["text":.string("Hello")])]))
        await #expect(throws:ComponentAdapterError.limit) {
            try await job.run([],directory:workers,timeout:.zero,check:{})
        }
        let task = Task { try await job.run([],directory:workers,check:{}) }
        task.cancel()
        await #expect(throws:CancellationError.self) { try await task.value }
        actor Grant {
            var active = true
            func check() throws {
                guard active else { throw ComponentAdapterError.denied }
                active = false
            }
        }
        let grant = Grant()
        await #expect(throws:ComponentAdapterError.denied) {
            try await job.run([],directory:workers,check:{ try await grant.check() })
        }
        #expect(try await job.run([],directory:workers,check:{}).bytes == Data("Hello".utf8))
    }

    @Test(.enabled(if: officeAvailable)) func sandboxedOpenXMLRoundTrip() async throws {
        let create = try FormatInvocation(profile:"docx", action:"transform", input:.object([
            "name":.string("report.docx"), "params":.object(["text":.string("Sample 报告")])]))
        let output = try await create.run([], directory:workers, check:{})
        #expect(output.bytes.starts(with:[80,75,3,4]))
        let inspect = try FormatInvocation(profile:"docx", action:"inspect",
            input:.object(["handle":.string(String(repeating:"a",count:64))]))
        let result = try await inspect.run([output.bytes],directory:workers,check:{})
        #expect(result.result["text"] == .string("Sample 报告"))
        await #expect(throws:ComponentAdapterError.invalid) {
            try await inspect.run([Data("bad".utf8)],directory:workers,check:{})
        }
    }

    @Test func pageStagesScopedOutputAndRejectsOtherDevice() async throws {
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
            {"id":"\#(action)","name":"Test","effects":["read"],"availability":["view"],
             "resources":["file"],"input":{"type":"object","additionalProperties":true},
             "output":{"type":"object","additionalProperties":true},
             "execution":{"adapter":"host","capability":"format","action":"\#(action)","version":1,"profile":{"id":"text"}}}
            """#
        }
        let connector = #"""
        {"resources":[{"id":"file","type":"directory"}],"operations":[\#(descriptor("inspect")),\#(descriptor("transform"))]}
        """#
        let view = #"""
        {"title":"Panel","dataSources":[{"id":"read","operation":"inspect"},{"id":"build","operation":"transform"}],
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
            try state.saveBinding(.object(["installation":.string(id),"area":.id(area.id),"kind":.string("connector"),
                "entry":.string("source"),"resources":.array([.string("file")]),
                "operations":.array([.string("inspect"),.string("transform")])]),registry:registry)
            let source = try #require(state.bindings?.last)
            try state.saveBinding(.object(["installation":.string(id),"area":.id(area.id),"kind":.string("view"),
                "entry":.string("panel"),"connector":.id(source.id)]),registry:registry)
            return try #require(state.bindings?.last)
        }
        let capacity = FormatCapacity()
        let delivery = ComponentDelivery(testHostHandler: {
            try await FormatHost.execute($0, directory: workers, capacity: capacity)
        })
        @Sendable func call(_ name:String, _ input:CJ, device:UUID? = nil) async throws -> CJ {
            try await service.invokePage(.object(["action":.string("invoke"),"hostCapabilities":HostCapability.advertisement,
                "binding":.id(page.id),"version":.int(page.version),"area":.id(area.id),"operation":.string(name),
                "requestID":.id(UUID()),"readOnly":.bool(true),"input":input]),device:device ?? second.id,delivery:delivery)
        }
        let result = try await call("transform",.object(["name":.string("synthetic.txt"),
                                                         "params":.object(["text":.string("Hello 你好")])]))
        let handle = try #require(result["data"]?["file"]?["handle"])
        let input = CJ.object(["handle":handle])
        try await expectFormatLimit(capacity) { try await call("inspect", input) }
        let read = try await call("inspect",input)
        #expect(read["data"]?["result"]?["text"] == .string("Hello 你好"))
        await #expect(throws:(any Error).self) { try await call("inspect",input,device:first.id) }
        try await service.store.update { state in state.devices?.host = nil }
        await #expect(throws:(any Error).self) { try await call("inspect",input) }
    }
}
#endif
