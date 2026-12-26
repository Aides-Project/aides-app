import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct NextcloudFileAccessTests {
    private typealias Value = ComponentJSON
    private let fields = Value.object(["path":.string("Work"),"offset":.number(0),"name":.string("Copy.txt"),"page":.number(1)])
    private let row = Value.object(["name":.string("Notes.txt"),"size":.number(4),"path":.string("Work/Notes.txt"),
        "kind":.string("file"),"etag":.string("\"v1\""),"code":.number(200)])
    private let file = Value.object(["name":.string("Notes.txt"),"size":.number(4),"kind":.string("staged"),
        "mediaType":.string("text/plain"),"digest":.string(String(repeating:"a",count:64)),
        "handle":.string(String(repeating:"b",count:64))])
    private let folder = Value.string(String(repeating:"c",count:64))
    private var browse: Value { .object(["status":.string("partial"),"path":.string("Work"),"items":.array([row])]) }
    private var download: Value { browse.updating("status",.string("ok")).updating("path",row["path"]).updating("file",file) }
    private var preview: Value {
        file.updating("digest",nil).updating("handle",nil)
            .updating("preview",.object(["type":.string("text"),"text":.string("SAFE")]))
    }

    private func action(_ id: String) -> Value {
        .object(["id":.string(id),"operation":.string(id)])
    }

    private func setup(output: Bool = true, storage: Bool = true, read: Bool = true,
                       root: String = "/Private", rule: String = "/Private") async -> (ComponentClient,Value) {
        let area = UUID(), accountID = UUID().uuidString
        let names = ["browse","previewfile","versions","download","filelist","preview","save"]
        let operations: [Value] = names.map { id in
            let local = ["filelist":"list","preview":"preview","save":"create"][id]
            let exec = Value.object(["adapter":.string("host"),"version":.number(1),
                "action":.string(local ?? "read"),"capability":.string(local == nil ? "service" : "file")])
                .updating("profile",local == nil ? .object(["id":.string("nextcloud")]) : nil)
            return Value.object(["id":.string(id),"resources":.array([.string("dav")]),
                "availability":.array([.string("view")]),"execution":exec])
                .updating("connection",local == nil ? .string("nextcloud") : nil)
        }
        let service = Value.object(["operations":.array(operations),"connections":.array([.object([
            "id":.string("nextcloud"),"origin":.string("https://nextcloud.invalid")])])])
        let package = Value.object(["id":.string("I"),"manifest":.object(["id":.string("webdav")]),
            "connectors":.object(["nextcloud":service])])
        let account = Value.object(["id":.string(accountID),"installation":.string("I"),"name":.string("Files"),
            "method":.string("appPassword"),"entry":.string("nextcloud"),"declaration":.string("nextcloud"),
            "origin":.string("https://nextcloud.invalid"),"scopes":.array(read ? [.string("dav.list"),.string("dav.read"),
                .string("dav.versions")] : [.string("dav.list")]),
            "serviceOperations":.array(names.prefix(4).map(Value.string))])
        let base = Value.object(["installation":.string("I"),"area":.string(area.uuidString),
            "version":.number(1),"enabled":.bool(true),"entry":.string("nextcloud")])
        let page = base.updating("id",.string("v")).updating("kind",.string("view"))
            .updating("connector",.string("c")).updating("connectorVersion",.number(1))
        let purposes = Value.array(storage ? [.string("display"),.string("storage")] : [.string("display")])
        let grants = Value.object(["output":.object(["resource":.string(root),"actions":.array([.string("create")])])])
        let binding = base.updating("id",.string("c")).updating("kind",.string("connector"))
            .updating("connection",.string(accountID)).updating("operations",.array(names.map(Value.string)))
            .updating("resources",.array([.string(root)])).updating("dataPurposes",purposes)
            .updating("resourcePurposes",.object([rule:purposes])).updating("fileSelections",output ? grants : nil)
        let catalog = Value.object(["revision":.number(1),"installations":.array([package]),
            "bindings":.array([binding,page]),"connections":.array([account])])
        let client = ComponentClient(area:area) { _ in catalog }
        await client.refresh()
        return (client,page)
    }

    @Test func nativePreviewUsesCurrentReadableRowAndClearsPrivateResult() async throws {
        let (client,page) = await setup(output:false,storage:false)
        let context = try #require(client.storageContext(page))
        let access = try #require(context.nextcloud)
        #expect(access.allowed.isDisjoint(with:["filelist","save","preview"]))
        #expect(access.permits("versions",row:row,listing:browse,fields:fields))
        #expect(context.canPreviewWebDAV(row,listing:browse,fields:fields))
        #expect(!context.canPreviewWebDAV(row,listing:browse,fields:fields.updating("path",.string("Other"))))
        for (key,value) in ["code":Value.number(403),"etag":.string("W/\"v1\""),"kind":.string("folder"),
                            "size":.number(131073),"path":.string("Work/Other.txt")] {
            let invalid = row.updating(key,value)
            #expect(!context.canPreviewWebDAV(invalid,listing:browse.updating("items",.array([invalid])),fields:fields))
        }
        var output = preview
        let item = try client.consumeFilePreview(&output,action:action("previewfile"),page:page,submittedEpoch:client.epoch)
        guard case .text("SAFE") = item.content else { Issue.record(); return }
        #expect(output == .null)
        #expect(client.permitsOpenBitmap(item,page:page))
        output = preview.updating("file",file)
        #expect(throws:ServerError.self) {
            try client.consumeFilePreview(&output,action:action("previewfile"),page:page,submittedEpoch:client.epoch)
        }
        #expect(output == .null)
        client.invalidate()
        #expect(!client.storageRead(action("previewfile"),page:page))
    }

    @Test func exactRootAndIndependentStorageConsent() async throws {
        let (client,page) = await setup(storage:false)
        let access = try #require(client.storageContext(page)?.nextcloud)
        #expect(access.allowed.contains("download"))
        #expect(!access.allowed.contains("save"))
        let (limited,view) = await setup(read:false)
        let metadata = try #require(limited.storageContext(view)?.nextcloud)
        #expect(metadata.allowed == ["browse"])
        let (mismatch,other) = await setup(root:"/Café",rule:"/Cafe\u{301}")
        #expect(mismatch.storageContext(other) == nil)
    }

    @Test func selectedFolderRequiresSuccessfulChildAndClearsOldSelection() async throws {
        let (client,page) = await setup()
        let context = try #require(client.storageContext(page))
        let child = row.updating("kind",.string("folder")).updating("name",.string("旅行")).updating("path",.string("Work/旅行"))
        let denied = child.updating("name",.string("Other")).updating("path",.string("Work/Other")).updating("code",.number(403))
        let source = action("browse").updating("input",.object(["path":.string("$state.path"),"offset":.string("$state.offset")]))
        let selected = fields.updating("item",row["path"]).updating("etag",row["etag"]).updating("offset",.number(8))
        let folders = try #require(ComponentStorageFolders(storage:context,source:source,fields:selected,
            result:browse.updating("items",.array([child,denied,row]))))
        #expect(folders.children.map(\.path) == ["Work/旅行"])
        #expect(folders.moving(to:"Work/Other",fields:selected) == nil)
        let moved = try #require(folders.moving(to:"Work/旅行",fields:selected))
        #expect(moved.text("item").isEmpty && moved.text("etag").isEmpty && moved["offset"]?.intValue == 0)
    }

    @Test func temporaryDescriptorIsPrivateAndScopedToVerifiedSaveOrPreview() async throws {
        let (client,page) = await setup()
        let context = try #require(client.storageContext(page))
        let access = try #require(context.nextcloud)
        #expect(NextcloudStagedFile.canSave("Copy.TXT",original:"Notes.txt"))
        #expect(!NextcloudStagedFile.canSave("Copy.app",original:"Notes.txt"))
        #expect(!NextcloudStagedFile.canSave("../Copy.txt",original:"Notes.txt"))
        let stage = try NextcloudStagedFile(output:download,row:row,storage:context,epoch:client.epoch)
        #expect(stage.visible["file"]?["handle"] == nil && stage.visible["file"]?["digest"] == nil)
        let local = access.projection(.object(["directory":folder,"items":.array([file])]),source:"filelist")
        #expect(local.items("items").isEmpty && local["directory"] == folder)
        let data = ["browse":browse,"filelist":local]
        let previewAction = action("preview").updating("input",.object(["handle":.string("$result.file"),"page":.string("$state.page")]))
        let save = action("save").updating("input",.object(["handle":.string("$result.file"),
            "directory":.string("$data.filelist.directory"),"name":.string("$state.name")]))
        for route in [previewAction,save] {
            let input = try ComponentPage.parameters(route,state:fields,row:.null,data:data,result:stage.visible)
            let sent = try stage.request(route,input:input,storage:context,epoch:client.epoch,fields:fields,data:data)
            #expect(sent["handle"] == file)
            #expect(throws:(any Error).self) {
                try stage.request(route,input:input,storage:context,epoch:UUID(),fields:fields,data:data)
            }
            #expect(throws:(any Error).self) {
                try stage.request(route,input:input,storage:context,epoch:client.epoch,fields:fields,data:[:])
            }
        }
        var output = preview.updating("file",file)
        #expect(stage.matches(output))
        _ = try client.consumeFilePreview(&output,action:previewAction,page:page,submittedEpoch:client.epoch)
        #expect(output == .null)
        #expect(throws:ServerError.self) {
            try NextcloudStagedFile(output:download,row:row.updating("etag",.string("\"new\"")),storage:context,epoch:client.epoch)
        }
    }
}
