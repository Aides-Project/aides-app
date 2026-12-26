import AidesCore
import Foundation
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor struct EcoDropUIActionTests {
    typealias J = ComponentJSON
    private let root = J.string("dbid:account/123/id:root")
    private let version = J.string(String(repeating:"e",count:64))
    private let name = J.string("Report.txt")
    private let handle = J.string(String(repeating:"a",count:64))
    private let id = J.string("id:report")
    private let digest = J.string(String(repeating:"b",count:64))
    private var remote: J {
        .object(["title":name,"id":id,"version":version,"type":.string("file"),"path":id,
                 "downloadable":.bool(true),"size":.number(80)])
    }
    private var fields: J {
        .object(["folder":.string(""),"replaceid":id,"replaceversion":version,"replacing":.bool(true)])
    }
    private var local: J { .object(["handle":handle,"name":name]) }
    private func values(_ row: J) -> [String:J] {
        ["browse":.object(["folder":.string(""),"resource":root,"status":.string("ok"),
                           "items":.array([row]),"version":.string("directory-version")]),
         "list":.object(["items":.array([local])])]
    }

    private func access(_ signed: [String] = ["browse","upload","replace","preview"],
                        grant: Bool = true) -> ComponentDriveActions {
        let profile = ComponentStorageProfile.dropbox
        let account = J.object(["entry":.string("dropbox"),"declaration":.string("dropbox"),
            "method":.string("oauth"),"origin":.string(profile.origin),"scopes":.array(profile.permissions.map(J.string)),
            "serviceOperations":.array(signed.map(J.string))])
        let names = ["list","read","browse","preview","upload","replace"]
        let grants = J.object(["source":.object(["resource":root,"actions":.array(["list","read"].map(J.string))])])
        let binding = J.object(["operations":.array(names.map(J.string)),"resources":.array([root]),
                                "fileSelections":grant ? grants : .object([:])])
        let ops = names.map { name -> J in
            let file = name == "list" || name == "read"
            let action = file ? name : (name == "replace" ? "update" : name == "upload" ? "create" : "read")
            let exec = J.object(["adapter":.string("host"),"version":.number(1),"action":.string(action),
                                 "capability":.string(file ? "file" : "service")])
                .updating("profile",file ? nil : .object(["id":.string("dropbox")]))
            return J.object(["id":.string(name),"availability":.array([.string("view")]),"execution":exec,
                             "resources":.array([.string("folder")]),"effects":.array([.string("read")])])
                .updating("connection",file ? nil : .string("dropbox"))
        }
        return ComponentDriveActions(profile:profile,storage:.init(profile:profile,account:account,binding:binding),operations:ops)
    }

    private var read: J {
        .object(["id":.string("read"),"operation":.string("read"),"input":.object(["handle":.string("$row.handle")])])
    }

    private var replace: J {
        .object(["id":.string("replace"),"operation":.string("replace"),"input":.object([
            "folder":.string("$data.browse.folder"),"folderVersion":.string("$data.browse.version"),
            "resource":.string("$data.browse.resource"),"id":.string("$state.replaceid"),
            "version":.string("$state.replaceversion"),"handle":.string("$result.handle"),
            "name":.string("$result.name"),"digest":.string("$result.digest")])])
    }

    private func page() throws -> ComponentPage {
        let sources = ["browse","list"].map { J.object(["id":.string($0),"operation":.string($0)]) }
        let preview = J.object(["id":.string("preview"),"operation":.string("preview")])
        return try ComponentPage(.object(["title":.string("Files"),"dataSources":.array(sources),
            "actions":.array([read,replace,preview]),"layout":.array([.object(["type":.string("text"),"text":name])])]))
    }

    @Test func previewNeedsDownloadableContentButNoHostFolder() throws {
        let action = J.object(["type":.string("button"),"action":.string("preview")])
        let data = values(remote)
        let page = try page()
        let viewer = access(["browse","preview"],grant:false)
        #expect(viewer.shows(action,page:page,row:remote,data:data,fields:fields))
        #expect(!viewer.shows(action,page:page,row:remote.updating("downloadable",nil),data:data,fields:fields))
        #expect(!viewer.needsList(after:data["browse"],fields:fields))
        #expect(!access(["browse"]).shows(action,page:page,row:remote,data:data,fields:fields))
        #expect(!access().mayOfferRecords("browse",value:data["browse"] ?? .null,fields:fields))
        #expect(access().needsList(after:data["browse"],fields:fields))
        #expect(!access().needsList(after:data["browse"]?.updating("resource",.string("other")),fields:fields))
    }

    @Test func replaceRequiresTheCurrentFileAndPreviouslyReviewedBytes() throws {
        let drive = access(), page = try page(), data = values(remote)
        let node = J.object(["type":.string("input"),"id":.string("replaceid")])
        let picker = try #require(drive.replacementPicker(for:node,page:page,data:data,state:.constant(fields)))
        #expect(picker.targets.count == 1 && picker.targets.first?.id == "id:report")
        var form = ComponentActionForm()
        form.fields = fields
        func review() throws {
            _ = try drive.request(read,row:local,data:data,page:page,form:&form)
            form.result = local.updating("digest",digest)
        }
        try review()
        let input = try drive.request(replace,row:local,data:data,page:page,form:&form)
        #expect(input["id"] == id && input["version"] == version && input["digest"] == digest)
        #expect(throws:ComponentPage.Invalid.self) {
            try drive.request(replace,row:local,data:data,page:page,form:&form)
        }
        for row in [remote.updating("title",.string("Different.txt")),remote.updating("version",.string(String(repeating:"d",count:64))),
                    remote.updating("path",.string("id:other/id:report")),remote.updating("downloadable",.bool(false))] {
            try review()
            #expect(throws:ComponentPage.Invalid.self) {
                try drive.request(replace,row:local,data:values(row),page:page,form:&form)
            }
        }
        try review()
        let revoked = access(["browse","upload"])
        #expect(throws:ComponentPage.Invalid.self) {
            try revoked.request(replace,row:local,data:data,page:page,form:&form)
        }
        try review()
        form.fields = fields.updating("replacing",.bool(false))
        #expect(throws:ComponentPage.Invalid.self) {
            try drive.request(replace,row:local,data:data,page:page,form:&form)
        }
    }
}
