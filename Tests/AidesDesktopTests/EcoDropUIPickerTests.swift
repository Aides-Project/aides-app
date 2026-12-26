import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct EcoDropUIPickerTests {
    typealias J = ComponentJSON
    private let profile = ComponentStorageProfile.dropbox
    private let resource = "dbid:example_1/42/id:docs"
    private var account: J {
        .object(["id":.string("one"),"entry":.string("dropbox"),"declaration":.string("dropbox"),
                 "method":.string("oauth"),"origin":.string(profile.origin),"scopes":.array(profile.permissions.map(J.string)),
                 "serviceOperations":.array(["browse","download","upload"].map(J.string))])
    }

    @Test func signedScopeIntersectionAndNoModelAccess() throws {
        #expect(profile.fileRoles(account) == ["source","output"])
        #expect(profile.fileRoles(account.updating("serviceOperations",nil)).isEmpty)
        #expect(profile.fileRoles(account.updating("scopes",.array(profile.permissions.dropLast().map(J.string)))) == ["output"])
        #expect(profile.fileRoles(account.updating("scopes",.array([.string("files.content.read")]))).isEmpty)
        #expect(profile.fileRoles(account.updating("method",.string("token"))).isEmpty)
        #expect(!profile.allowsCloud(account))
        #expect(profile.acceptsResources([resource]))
        for root in ["id:docs","dbid:example_1/ns/id:docs",resource + "/id:other",resource + "/..","dbid:one/2/root"] {
            #expect(!profile.acceptsResources([root]))
        }
        #expect(!profile.acceptsResources([resource,resource]))
    }

    @Test func verifySelectionAndClearOldGrants() throws {
        let key = String(repeating:"e",count:64)
        let folder = J.object(["id":.string(key),"title":.string("Reports")])
        func choices(_ rows: [J]) throws -> DropboxFolderList {
            try .init(.object(["items":.array(rows),"partial":.bool(false)]))
        }
        let list = try choices([folder])
        let row = try #require(list.items.first)
        let response = J.object(["selectedID":.string(key),"resource":.string(resource)])
        #expect(try list.selection(row,response:response) == resource)
        #expect(throws:(any Error).self) { try list.selection(row,response:response.updating("selectedID",nil)) }
        #expect(throws:(any Error).self) { try choices([folder,folder]) }
        #expect(throws:(any Error).self) { try choices([folder.updating("title",.string("public/reports"))]) }
        var draft = BindingDraft(existing:.object(["connection":.string("one"),"resources":.array([.string(resource)]),
            "operations":.array([.string("upload")]),"eligible":.bool(true),
            "fileSelections":.object(["source":.object([:]),"output":.object([:])])]))
        var files = ComponentFileChoices()
        draft.selectStorage(.dropbox,account:"two",files:&files)
        #expect(draft.value.strings("resources").isEmpty && draft.value.strings("operations").isEmpty)
        #expect(!draft.value.flag("eligible") && files.removed == ["source","output"])
        #expect(L10n.lookup("List Dropbox folders…",language:.simplifiedChinese) == "列出 Dropbox 文件夹…")
    }
}
