import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN09SyncTests {
    @Test func folderCursorCommitDeleteMoveResetAndRestart() async throws {
        let root = try DropboxItem(DropboxPeer.root,scope:"test")
        let get: CJ = .object(["path":.string("id:project"),"include_has_explicit_shared_members":.bool(true),"include_deleted":.bool(false)])
        let changed = DropboxPeer.change(DropboxPeer.file,["path_lower":.string("/project/b.txt"),
            "path_display":.string("/Project/B.txt"),"name":.string("B.txt")])
        let deletion = CJ.object([".tag":.string("deleted"),"path_lower":.string("/project/a.txt")])
        let start = DropboxPeer.change(EcoN09CatalogTests.list,["include_deleted":.bool(true)])
        let peer = try DropboxPeer([
            .init("2/files/list_folder",start,DropboxPeer.page([DropboxPeer.file,DropboxPeer.file],token:"one")),
            .init("2/files/get_metadata",get,DropboxPeer.root),
            .init("2/files/list_folder/continue",.object(["cursor":.string("one")]),DropboxPeer.page([deletion],more:true,token:"two")),
            .init("2/files/get_metadata",get,DropboxPeer.root),
            .init("2/files/list_folder/continue",.object(["cursor":.string("two")]),DropboxPeer.page([changed],token:"three")),
            .init("2/files/get_metadata",get,DropboxPeer.root),
            .init("2/files/list_folder/continue",.object(["cursor":.string("three")]),
                  .object(["error":.object([".tag":.string("reset")])]),status:409),
            .init("2/files/list_folder",start,DropboxPeer.page([],token:"four")),
            .init("2/files/get_metadata",get,DropboxPeer.root)
        ])
        let api = try peer.handle()
        var state = SyncCheckpoint(lock:"test",queryVersion:"test",mode:.delta,selector:api.root.selector)
        try state.accept(await api.delta(state.cursor,parent:root))
        try state.publish()
        #expect(state.committed?.rows.count == 1)
        try state.accept(await api.delta(state.cursor,parent:root))
        #expect(state.committed?.rows.values.first?["title"] == .string("A.txt"))
        let disk = try JSONEncoder().encode(state)
        state = try JSONDecoder().decode(SyncCheckpoint.self,from:disk)
        #expect(state.cursor.next == "two")
        try state.accept(await api.delta(state.cursor,parent:root))
        try state.publish()
        #expect(state.committed?.rows.values.first?["title"] == .string("B.txt"))
        try state.accept(await api.delta(state.cursor,parent:root))
        #expect(state.cursor.baseline == nil && state.committed?.token == "three")
        try state.accept(await api.delta(state.cursor,parent:root))
        try state.publish()
        #expect(state.committed?.token == "four" && state.committed?.rows.isEmpty == true)
        #expect(await peer.steps.isEmpty)
    }

    @Test func sharingChangesPurgeEntriesAndBadPagesAreAtomic() throws {
        let root = try DropboxItem(DropboxPeer.root,scope:"test")
        let api = try DropboxPeer([]).handle()
        let shared = DropboxPeer.change(DropboxPeer.file,["sharing_info":.object([:])])
        let invalid = DropboxPeer.change(DropboxPeer.file,["path_lower":.string("/other/file")])
        let page = try DropboxPage(DropboxPeer.page([DropboxPeer.file,shared]))
        var state = SyncCheckpoint(lock:"test",queryVersion:"test",mode:.delta,selector:api.root.selector)
        try state.accept(.page(api.deltas(page,parent:root),next:nil,baseline:page.cursor))
        try state.publish()
        #expect(state.committed?.rows.isEmpty == true)
        #expect(throws:ComponentAdapterError.denied) {
            try api.deltas(DropboxPage(DropboxPeer.page([DropboxPeer.file,invalid])),parent:root)
        }
    }
}
