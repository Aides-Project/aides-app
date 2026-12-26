import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct DocumentProjectionTests {
    @Test func metadataIsOptionalAndPreviewRequiresTheSameCopy() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try LookupFixture(root)
        let store = try StateStore(directory:root,defaultState:fixture.state)
        let document = fixture.first
        let connector = try #require(fixture.state.bindings?.first(where: { $0.id == document.binding }))
        let gateway = OperationGateway(registry:fixture.registry)
        let device = fixture.pin.deviceID
        let legacy = try await gateway.documentRows(binding:connector,device:device,query:nil,store:store)
        #expect(legacy["items"]?.list.first?["updated"] == nil)
        let detailed = try await gateway.documentRows(binding:connector,device:device,query:nil,detailed:true,store:store)
        let row = try #require(detailed["items"]?.list.first)
        #expect(row["updated"] != nil && row["type"] == .string("MD") && row["indexed"] == .bool(false))
        #expect(detailed["items"]?.list.last?["updated"] == nil)
        #expect(fixture.audit.physicalReads.isEmpty)
        try await gateway.rebuild(document,store:store)
        let refreshed = try await gateway.documentRows(binding:connector,device:device,query:nil,detailed:true,store:store)
        #expect(refreshed["items"]?.list.first?["indexed"] == .bool(true))
        func preview(_ id: UUID, _ version: Int) async throws -> CJ {
            try await gateway.documentRows(binding:connector,device:device,query:nil,document:id,version:version,store:store)
        }
        let sample = try await preview(document.id,document.version)
        #expect(sample["items"]?.list.first?["text"]?.text == "Offline evidence")
        await #expect(throws: ComponentAdapterError.self) { try await preview(document.id,document.version+1) }
        await #expect(throws: ComponentAdapterError.self) { try await preview(UUID(),document.version) }
        try await store.update { $0.documents = [] }
        await #expect(throws: ComponentAdapterError.self) { try await preview(document.id,document.version) }
    }
}

extension DocumentProjectionTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_LIBRARY_ZIP"] != nil))
    func pairedLibraryPageRequiresAnExplicitPreviewGrantAndVerifiedMetadata() async throws {
        let file = try #require(ProcessInfo.processInfo.environment["AIDES_LIBRARY_ZIP"])
        let archive = try ComponentArchive.unpack(Data(contentsOf:URL(fileURLWithPath:file)))
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let host = try AidesServer.Host(environment:["AIDES_DATA_DIR": root.appending(path:"workspace").path])
        let service = try await AidesService(host:host)
        let registry = ComponentRegistry(workspace:host.directory)
        let device = PairedDevice(name:"Synthetic device")
        let area = Area(name:"Reading",icon:.book,sortOrder:0)
        let (connector, view, doc) = try await service.store.update { state in
            state.app.areas = [area]
            state.app.devices = [device]
            try registry.install(archive,state:&state)
            let installation = try #require(state.installed?.keys.first)
            try state.saveBinding(.object(["installation":.string(installation),"area":.id(area.id),"kind":.string("connector"),
                "entry":.string("documents"),"operations":.array(["list","search","preview"].map(CJ.string))]),registry:registry)
            let source = try #require(state.bindings?.last)
            try state.saveBinding(.object(["installation":.string(installation),"area":.id(area.id),"kind":.string("view"),
                "entry":.string("library"),"connector":.id(source.id)]),registry:registry)
            let page = try #require(state.bindings?.last)
            let bytes = Data("Synthetic passage · 独立验收".utf8)
            let copy = LibraryDocument(binding:source.id,name:"Notes.md",digest:LocalImport.digest(bytes),version:5)
            try LocalImport.makeDirectory(registry.file(copy.id).deletingLastPathComponent())
            try bytes.write(to:registry.file(copy.id))
            state.documents = [copy]
            return (source,page,copy)
        }
        let gateway = OperationGateway(registry:registry)
        let snapshot = await service.store.snapshot()
        let presentation = try #require(snapshot.installed?[view.component]?.definition(view)?["presentationVersion"])
        let common: [String:CJ] = ["binding":.id(view.id),"version":.int(view.version),"area":.id(area.id)]
        func manage(_ action: String, operation: String, input:CJ) async throws -> CJ {
            var request = common
            request["action"] = .string(action)
            request["presentationVersion"] = presentation
            request["hostCapabilities"] = HostCapability.advertisement
            request["operation"] = .string(operation)
            request["input"] = input
            request["readOnly"] = .bool(operation == "list")
            request["requestID"] = .id(UUID())
            return try await gateway.manage(.object(request),device:device.id,service:service)
        }
        if snapshot.installed?[view.component]?.definition(view)?["chat"] != nil {
            var oldClient = common
            oldClient["action"] = .string("page")
            oldClient["presentationVersion"] = presentation
            await #expect(throws: StorageError.self) {
                try await gateway.manage(.object(oldClient), device: device.id, service: service)
            }
        }
        let descriptor = try await manage("page",operation:"",input:.object([:]))
        #expect(descriptor["page"]?["presentationVersion"] == presentation)
        let listing = try await manage("invoke",operation:"list",input:.object(["metadata":.bool(true)]))
        let item = try #require(listing["data"]?["items"]?.list.first)
        #expect(item["id"] == .id(doc.id) && item["version"] == .int(doc.version) && item["updated"] != nil)
        let input = CJ.object(["document":.id(doc.id),"version":.int(doc.version)])
        let preview = try await manage("invoke",operation:"preview",input:input)
        let passage = try #require(preview["data"]?["items"]?.list.first)
        #expect(passage["text"]?.text.contains("独立验收") == true)
        #expect(passage["location"] != nil && passage["id"] == .id(doc.id) && passage["version"] == .int(doc.version))
        let catalog = try await manage("catalog",operation:"",input:.object([:]))
        let copy = try #require(catalog["documents"]?.list.first)
        #expect(copy["binding"] == .id(connector.id) && copy["id"] == passage["id"] && copy["name"] == passage["name"])
        #expect(copy["version"] == passage["version"])
        let search = try await manage("invoke",operation:"search",input:.object(["query":.string("独立验收")]))
        #expect(search["data"]?["items"]?.list.first?["text"] == passage["text"])
        try await service.store.update { state in
            var fields = state.components.settings[connector.id]?.objectValue ?? [:]
            fields["operations"] = .array(["list","search"].map(CJ.string))
            state.components.settings[connector.id] = .object(fields)
        }
        await #expect(throws:ComponentAdapterError.self) { try await manage("invoke",operation:"preview",input:input) }
    }
}
