#if DEBUG
import Foundation
import AidesCore
import Testing
@testable import AidesServer

struct FileLocationProjectionTests {
    @Test func outputGrantCannotListExistingFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await FileSaveFixture.make(root)
        try Data("private".utf8).write(to:f.output.appending(path:"private.txt"))
        let workspace = try await f.service.store.update { state in
            let binding = try state.pageConnector(f.page)
            var settings = try #require(state.components.settings[binding.id]?.objectValue)
            var grants = try HostFileSelection.grants(.object(settings))
            grants["source"] = nil
            settings["fileGrants"] = try .encoding(grants)
            state.components.settings[binding.id] = .object(settings)
            return try #require(state.workspaceID)
        }
        let result = try await f.service.fileLocation(.init(workspace:workspace,area:f.page.area),device:f.second)
        let location = try #require(result.locations.first)
        #expect(location.root == f.output.lastPathComponent)
        #expect(location.outputRoot == location.root && location.actions == [.browse,.create])
        let browse = FileLocationRequest(workspace:workspace,area:f.page.area,reference:location.reference,action:.browse)
        let contents = try await f.service.fileLocation(browse,device:f.second)
        #expect(contents.items.isEmpty && contents.status == .empty)
    }

    @Test func malformedContinuationAndDuplicateHandlesAreRejected() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await FileSaveFixture.make(root)
        let workspace = try #require(await f.service.store.snapshot().workspaceID)
        let list = try await f.service.fileLocation(.init(workspace:workspace,area:f.page.area),device:f.second)
        let reference = try #require(list.locations.first?.reference)
        let scope = try await f.service.resolveFileLocation(reference,item:nil,device:f.second)
        let call = FileLocationRequest(workspace:workspace,area:f.page.area,reference:reference,action:.browse,offset:5)
        let item = CJ.object(["name":.string("tiny.txt"),"kind":.string("external"),"size":.int(1),
                              "handle":.string(Host.token())])
        for bad in [CJ.object(["items":.array([item]),"next":.int(5)]),
                    .object(["items":.array([item]),"next":.int(10001)]),
                    .object(["items":.array([item]),"more":.bool(true)]),
                    .object(["items":.array([item,item])])] {
            await #expect(throws:(any Error).self) {
                try await FileLocationProjection.page(bad,resolved:scope,request:call,device:f.second,store:f.service.store)
            }
        }
        let partial = CJ.object(["items":.array([]),"status":.string("partial"),"more":.bool(true),"offset":.int(105)])
        let response = try await FileLocationProjection.page(partial,resolved:scope,request:call,device:f.second,store:f.service.store)
        #expect(response.next == 105 && response.status == .partial && response.items.isEmpty)
        #expect(await f.service.store.snapshot().context.fileLocationTickets.isEmpty)
    }
}
#endif
