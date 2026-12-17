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
