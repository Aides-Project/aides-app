#if DEBUG
import Foundation
import AidesCore
import Testing
@testable import AidesServer

struct FileLocationGatewayTests {
    @Test func strictAttachmentAndPagedFileSources() throws {
        let attachments: CJ = .object(["properties":.object(["resource":.object([:])]),"additionalProperties":.bool(false)])
        #expect(try ResolvedFileLocation.hostListing(schema:attachments,resource:"attachments",offset:0)
            == .object(["resource":.string("attachments")]))
        #expect(throws:ComponentAdapterError.invalid) {
            try ResolvedFileLocation.hostListing(schema:attachments,resource:"attachments",offset:100)
        }
        let paged: CJ = .object(["properties":.object(["limit":.object(["maximum":.int(40)]),"offset":.object([:])])])
        #expect(try ResolvedFileLocation.hostListing(schema:paged,resource:"files",offset:80)
            == .object(["limit":.int(40),"offset":.int(80)]))
    }

    @Test func isolatedPickerAndRevocation() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await FileSaveFixture.make(root)
        let workspace = try #require(await f.service.store.snapshot().workspaceID)
        let context = FileLocationRequest(workspace:workspace,area:f.page.area)
        let list = try await f.service.fileLocation(context,device:f.second)
        let location = try #require(list.locations.first)
        func request(_ action:FileLocationAction, item:String? = nil, offset:Int = 0,
                     query:String = "", destination:String? = nil) -> FileLocationRequest {
            .init(workspace:workspace,area:f.page.area,reference:location.reference,action:action,
                  item:item,offset:offset,query:query,destination:destination)
        }
        let rows = try await f.service.fileLocation(request(.browse,query:"A.TXT"),device:f.second)
        let selected = try #require(rows.items.first)
        #expect(rows.items.count == 1 && selected.name == "a.txt")
        let privateItem = try await f.service.resolveFileLocation(location.reference,item:selected.id,device:f.second)
        let data = String(decoding:try JSONEncoder().encode(rows),as:UTF8.self)
        #expect(!data.contains(try #require(privateItem.item?.object)))
        #expect(!data.contains(root.lastPathComponent))
        let selection = request(.select,item:selected.id,destination:f.page.id.uuidString)
        #expect(try await f.service.fileLocation(selection,device:f.second).selection == privateItem.item?.object)
        await #expect(throws:ComponentAdapterError.denied) { try await f.service.fileLocation(selection,device:f.first) }
        for invalid in [request(.select,item:selected.id),request(.read,item:selected.id),request(.create),request(.select,item:"../../a.txt"),
                        request(.browse,item:selected.id),request(.select,item:selected.id,destination:UUID().uuidString),
                        request(.browse,offset:-1),request(.browse,offset:10_001),request(.browse,query:"\u{0}")] {
            await #expect(throws:(any Error).self) { try await f.service.fileLocation(invalid,device:f.second) }
        }
        let changed = f.folder.appending(path:"a.txt")
        try Data("changed".utf8).write(to:changed,options:.atomic)
        await #expect(throws:(any Error).self) { try await f.service.fileLocation(selection,device:f.second) }
        try await f.service.store.update { state in
            let i = try #require(state.bindings?.firstIndex { $0.id == location.reference.binding })
            state.bindings?[i].generation = UUID()
        }
        await #expect(throws:ComponentAdapterError.denied) {
            try await f.service.fileLocation(request(.browse),device:f.second)
        }
        let newList = try await f.service.fileLocation(context,device:f.second)
        let refreshed = try #require(newList.locations.first?.reference)
        #expect(refreshed != location.reference)
        try await f.disableFileSource()
        #expect(try await f.service.fileLocation(context,device:f.second).locations.isEmpty)
        await #expect(throws:ComponentAdapterError.denied) {
            try await f.service.fileLocation(.init(workspace:workspace,area:f.page.area,
                reference:refreshed,action:.browse),device:f.second)
        }
    }

    @Test func metadataOnlyDoesNotImplyContentOrTransfer() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await FileSaveFixture.make(root,grants:["list"])
        let workspace = try #require(await f.service.store.snapshot().workspaceID)
        let list = try await f.service.fileLocation(.init(workspace:workspace,area:f.page.area),device:f.second)
        let location = try #require(list.locations.first)
        #expect(location.actions.isDisjoint(with:[.select,.read,.preview,.download]))
        let request = FileLocationRequest(workspace:workspace,area:f.page.area,reference:location.reference,action:.browse)
        let contents = try await f.service.fileLocation(request,device:f.second)
        #expect(contents.items.count == 3)
        #expect(contents.items.allSatisfy { $0.actions.isEmpty })
        let child = try #require(contents.items.first)
        await #expect(throws:ComponentAdapterError.denied) {
            try await f.service.fileLocation(.init(workspace:workspace,area:f.page.area,reference:location.reference,
                                                  action:.select,item:child.id),device:f.second)
        }
        let external = root.appending(path:"secret.txt")
        try Data("private".utf8).write(to:external)
        try FileManager.default.createSymbolicLink(at:f.folder.appending(path:"escape.txt"),withDestinationURL:external)
        let unsafe = try? await f.service.fileLocation(request,device:f.second)
        #expect(unsafe?.items.contains { $0.name == "escape.txt" } != true)
    }
}
#endif
