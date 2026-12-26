import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// A closed synthetic peer. Unexpected verbs, route segments, parameters or
/// requests are failures. No caller-provided entry ever becomes a network URL.
actor DropboxPeer {
    static let root: CJ = .object([".tag":.string("folder"),"id":.string("id:project"),
        "name":.string("Project"),"path_lower":.string("/project"),"path_display":.string("/Project")])
    static let file: CJ = .object([".tag":.string("file"),"id":.string("id:doc"),"rev":.string("123456789a"),
        "name":.string("A.txt"),"path_lower":.string("/project/a.txt"),"path_display":.string("/Project/A.txt"),
        "server_modified":.string("2026-05-01T00:00:00Z"),"size":.int(3),"is_downloadable":.bool(true),
        "content_hash":.string("4f8b42c22dd3729b519ba6f68d2da7cc5b2d606d05daed5ad5128cc03e6c6358")])
    static let me: CJ = .object(["account_id":.string("dbid:alpha"),
        "root_info":.object(["home_namespace_id":.string("123")])])

    static func change(_ row:CJ, _ fields:[String:CJ]) -> CJ {
        .object((row.objectValue ?? [:]).merging(fields) { _, value in value })
    }
    static func json(_ row:CJ, status:Int = 200) throws -> ServiceResponse {
        try ServiceResponse(status:status,headers:["content-type":"application/json"],body:JSONEncoder().encode(row))
    }
    static func page(_ rows:[CJ], more:Bool = false, token:String = "p2") -> CJ {
        .object(["entries":.array(rows),"has_more":.bool(more),"cursor":.string(token)])
    }

    struct Step: Sendable {
        let path: String
        let args: CJ
        let reply: ServiceResponse
        init(_ path:String, _ args:CJ, _ reply:CJ, status:Int = 200) throws {
            self.path = path
            self.args = args
            self.reply = try DropboxPeer.json(reply,status:status)
        }
    }
    var steps: [Step]
    init(_ steps:[Step]) { self.steps = steps }

    func respond(_ command:ServiceCommand, _ path:[String]) throws -> ServiceResponse {
        guard !steps.isEmpty else { throw ComponentAdapterError.failed }
        let step = steps.removeFirst()
        let value: CJ
        switch command {
        case .query(let query): value = query
        case .post(let mutation): value = mutation
        default: throw ComponentAdapterError.failed
        }
        #expect(step.path == path.joined(separator:"/"))
        #expect(step.args == value)
        return step.reply
    }

    nonisolated static func api(send:@escaping DropboxAPI.Send) throws -> DropboxAPI {
        try DropboxAPI(root:DropboxRoot("dbid:alpha/123/id:project",subject:"dbid:alpha"),scope:"test",send:send)
    }

    nonisolated func handle() throws -> DropboxAPI {
        try Self.api { command, path, _, _ in try await self.respond(command,path) }
    }
}

struct EcoN09CatalogTests {
    static let list: CJ = .object(["path":.string("id:project"),"recursive":.bool(false),
        "include_mounted_folders":.bool(false),"include_has_explicit_shared_members":.bool(true),"include_deleted":.bool(false),
        "include_non_downloadable_files":.bool(true),"limit":.int(100)])

    @Test func accountIsRecheckedAndListingFollowsOnlyItsOwnCursor() async throws {
        let shared = DropboxPeer.change(DropboxPeer.file,["sharing_info":.object(["read_only":.bool(false)])])
        let peer = try DropboxPeer([
            .init("2/users/get_current_account",.null,DropboxPeer.me),
            .init("2/files/get_metadata",.object(["path":.string("id:project"),"include_has_explicit_shared_members":.bool(true),"include_deleted":.bool(false)]),DropboxPeer.root),
            .init("2/files/list_folder",Self.list,DropboxPeer.page([DropboxPeer.file],more:true)),
            .init("2/files/list_folder/continue",.object(["cursor":.string("p2")]),DropboxPeer.page([DropboxPeer.file,shared]))
        ])
        let api = try peer.handle()
        try await api.verify()
        let parent = try await api.resolve("")
        let result = try await api.listing(parent)
        #expect(result.partial)
        #expect(result.rows.map(\.id) == ["id:doc"])
        #expect(result.rows.first?.row("")["path_lower"] == nil)
        #expect(await peer.steps.isEmpty)
    }

    @Test func deniedSharedRootsAndForeignChildrenCannotBeSelected() throws {
        let root = try DropboxItem(DropboxPeer.root,scope:"test")
        for change: [String:CJ] in [["sharing_info":.object([:])],["symlink_info":.object([:])],
            ["path_lower":.string("/project-b/a.txt"),"path_display":.string("/Project-B/A.txt")],
            ["path_lower":.string("/project/sub/a.txt"),"path_display":.string("/Project/Sub/A.txt")]] {
            #expect(throws:ComponentAdapterError.denied) {
                try DropboxItem(DropboxPeer.change(DropboxPeer.file,change),scope:"test",parent:root)
            }
        }
        #expect(throws:ComponentAdapterError.denied) {
            try DropboxItem(DropboxPeer.change(DropboxPeer.root,["shared_folder_id":.string("123")]),scope:"test")
        }
        let a = try DropboxItem(DropboxPeer.file,scope:"a")
        let b = try DropboxItem(DropboxPeer.file,scope:"b")
        #expect(a.version != b.version)
        #expect(throws:ComponentAdapterError.invalid) { try DropboxPage(DropboxPeer.page([],token:"https://invalid")) }
    }

    @Test func cursorLoopAndVersionRaceStop() async throws {
        let root = try DropboxItem(DropboxPeer.root,scope:"test")
        let peer = try DropboxPeer([
            .init("2/files/list_folder",Self.list,DropboxPeer.page([],more:true)),
            .init("2/files/list_folder/continue",.object(["cursor":.string("p2")]),DropboxPeer.page([],more:true))
        ])
        let api = try peer.handle()
        await #expect(throws:ComponentAdapterError.conflict) { try await api.listing(root) }
        let next = DropboxPeer.change(DropboxPeer.file,["rev":.string("123456789b")])
        let race = try DropboxPeer([
            .init("2/files/list_folder",Self.list,DropboxPeer.page([DropboxPeer.file])),
            .init("2/files/get_metadata",.object(["path":.string("id:doc"),"include_has_explicit_shared_members":.bool(true),"include_deleted":.bool(false)]),next)
        ])
        let input = try DropboxItem(DropboxPeer.file,scope:"test").row("")
        await #expect(throws:ComponentAdapterError.conflict) { try await race.handle().select(input,parent:root) }
    }

    @Test func invalidRepliesAreNeverEmptyResults() throws {
        for status in [401,403,409,429,500,503,202,207] {
            let response = try DropboxPeer.json(.object([:]),status:status)
            #expect(throws:(any Error).self) { try DropboxAPI.decode(response) }
        }
        let malformed = ServiceResponse(status:200,headers:["content-type":"application/json"],
                                        body:Data(#"{"entries":[],"entries":[]}"#.utf8))
        #expect(throws:(any Error).self) { try DropboxAPI.decode(malformed) }
    }
}
