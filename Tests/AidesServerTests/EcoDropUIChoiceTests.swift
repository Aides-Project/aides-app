import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoDropUIChoiceTests {
    static let identity = CJ.object(["account_id":.string("dbid:one"),
                                     "root_info":.object(["home_namespace_id":.string("123")])])
    static func folder(_ name: String) -> [String:CJ] {
        [".tag":.string("folder"),"id":.string("id:docs"),"name":.string(name),
         "path_lower":.string("/"+name.lowercased()),"path_display":.string("/"+name)]
    }
    static func page(_ entries: [CJ], more: Bool = false) -> CJ {
        .object(["cursor":.string("private-cursor"),"entries":.array(entries),"has_more":.bool(more)])
    }

    @Test func projectionOnlyReturnsPrivateFolderNamesAndBoundChoices() async throws {
        func listing(_ scope: String, _ name: String) async throws -> DropboxChoices {
            try await DropboxChoices(subject:"dbid:one",scope:scope) { path, body in
                switch path {
                case ["users","get_current_account"]:
                    #expect(body == .null)
                    return Self.identity
                case ["files","list_folder"]:
                    #expect(body["path"] == .string(""))
                    #expect(body["recursive"] == .bool(false))
                    #expect(body["include_mounted_folders"] == .bool(false))
                    var shared = Self.folder("shared")
                    shared["sharing_info"] = .object([:])
                    return Self.page([.object(shared),.object([".tag":.string("file"),"name":.string("secret")])],more:true)
                case ["files","list_folder","continue"]:
                    #expect(body == .object(["cursor":.string("private-cursor")]))
                    return Self.page([.object(Self.folder(name))])
                default: throw ComponentAdapterError.denied
                }
            }
        }
        let list = try await listing("one","Documents")
        #expect(list.folders.count == 1 && !list.partial)
        let selected = try #require(list.folders.first)
        #expect(selected.key.utf8.count == 64)
        #expect(selected.projection == .object(["id":.string(selected.key),"title":.string("Documents")]))
        #expect(try list.select(selected.key).selector == "dbid:one/123/id:docs")
        let changed = try await listing("two","Documents")
        let renamed = try await listing("one","Renamed")
        for stale in [changed,renamed] {
            #expect(throws:ComponentAdapterError.conflict) { try stale.select(selected.key) }
        }
    }

    @Test func accountDriftTraversalDuplicateAndPaginationLoopFailClosed() async throws {
        await #expect(throws:ComponentAdapterError.denied) {
            try await DropboxChoices(subject:"dbid:two",scope:"other") { path,_ in
                #expect(path == ["users","get_current_account"])
                return Self.identity
            }
        }
        var nested = Self.folder("Docs")
        nested["path_lower"] = .string("/other/docs")
        nested["path_display"] = .string("/Other/Docs")
        for value in [Self.page([.object(nested)]),Self.page([],more:true),
                      Self.page([.object(Self.folder("A")),.object(Self.folder("B"))])] {
            await #expect(throws:ComponentAdapterError.conflict) {
                try await DropboxChoices(subject:"dbid:one",scope:"one") { path,_ in
                    path == ["users","get_current_account"] ? Self.identity : value
                }
            }
        }
    }

    #if DEBUG
    @Test func unrelatedInstallationAndCallerCannotListOrChoose() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let fixture = try await AccountFixture(root)
        let account = try await fixture.connect()
        let input: [String:CJ] = ["workspaceID":.id(account.workspace),"area":.id(fixture.area.id),
                                "installation":.id(account.installation),"connection":.id(account.id)]
        for device in [fixture.owner.id, fixture.remote.id, UUID()] {
            await #expect(throws:(any Error).self) { try await fixture.manage("dropboxChoices",input,as:device) }
            let forged = input.merging(["selectedID":.string("id:untrusted")]) { _,new in new }
            await #expect(throws:(any Error).self) { try await fixture.manage("dropboxChoices",forged,as:device) }
        }
    }
    #endif
}
