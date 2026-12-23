import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct ComponentStoragePreviewTests {
    let sample = ComponentJSON.object(["name":.string("Report.txt"),"size":.number(4),"kind":.string("staged"),
        "mediaType":.string("text/plain"),"preview":.object(["type":.string("text"),"text":.string("A123")])])
    let action = ComponentJSON.object(["id":.string("click"),"operation":.string("preview")])

    private func setup(_ profile: ComponentStorageProfile, granted: Bool = true,
                       approval: Bool = false, remote: Bool = false) async throws -> (ComponentClient,ComponentJSON) {
        let drive = profile != .webdav
        let name = remote ? "previewfile" : "preview"
        let service = drive || remote
        let permission = profile == .googledrive ? "drive.read" : drive ? "drive.download" : "dav.read"
        let scopes = [profile.required] + (granted ? [permission] : [])
        let execution = ComponentJSON.object(["adapter":.string("host"),"version":.number(1),
            "capability":.string(service ? "service" : "file"),"action":.string(service ? "read" : "preview")])
            .updating("profile",service ? .object(["id":.string(profile.rawValue)]) : nil)
        let op = ComponentJSON.object(["id":.string(name),"execution":execution,"availability":.array([.string("view")]),
            "output":.object(["properties":.object(["preview":.object(["type":.string("object")])])])])
            .updating("connection",service ? .string(profile.rawValue) : nil)
        let account = ComponentJSON.object(["id":.string("account"),"name":.string("Studio"),"installation":.string("I"),
            "origin":.string(profile.origin),"entry":.string(profile.rawValue),"method":.string(profile.method),
            "scopes":.array(scopes.map(ComponentJSON.string)),"declaration":.string(profile.rawValue)])
        let area = UUID()
        let binding = ComponentJSON.object(["area":.string(area.uuidString),"installation":.string("I"),"version":.number(1),"enabled":.bool(true)])
        let page = binding.updating("id",.string("view")).updating("kind",.string("view")).updating("connector",.string("connector"))
            .updating("connectorVersion",.number(1))
        let connector = binding.updating("id",.string("connector")).updating("kind",.string("connector"))
            .updating("entry",.string(profile.rawValue)).updating("connection",.string("account"))
            .updating("resources",.array([.string(profile == .googledrive ? "Id_A" : drive ? "D/F" : "dav")])).updating("operations",.array([.string(name)]))
        let package = ComponentJSON.object(["id":.string("I"),"connectors":.object([profile.rawValue:.object(["operations":.array([op])])])])
        let catalog = ComponentJSON.object(["revision":.number(1),"installations":.array([package]),
            "connections":.array([account]),"bindings":.array([page,connector])])
        let client = ComponentClient(area:area) { payload in
            switch payload["action"] {
            case .string("catalog"): return catalog
            case .string("invoke") where approval:
                return .object(["status":.string("waiting"),"approval":.string("approval"),"summary":.string("Preview")])
            case .string("invoke"), .string("approve"):
                return .object(["status":.string("ok"),"data":sample])
            default: throw ServerError.invalidResponse
            }
        }
        await client.refresh()
        return (client,page)
    }

    @Test func googleDrivePreviewRequiresReadButNoLocalFolderAndIsPurged() async throws {
        for granted in [false,true] {
            let (client,page) = try await setup(.googledrive,granted:granted,approval:true)
            #expect(client.storageRead(action,page:page) == granted)
            var output = sample
            if granted {
                _ = try client.consumeFilePreview(&output,action:action,page:page,submittedEpoch:client.epoch)
                #expect(output["preview"] == nil && !output.prettyJSON.contains("A123"))
            } else {
                #expect(throws:ServerError.self) {
                    try client.consumeFilePreview(&output,action:action,page:page,submittedEpoch:client.epoch)
                }
            }
        }
    }

    @Test func onlyLiveOneDrivePreviewsAreProjectedBeforePublication() async throws {
        for approval in [false,true] {
            let (client,page) = try await setup(.onedrive,approval:approval)
            #expect(client.isDrivePreview(action,page:page))
            let epoch = client.epoch
            var response = try await client.pageRequest("invoke",binding:page,fields:["operation":.string("preview"),"readOnly":.bool(false)])
            if approval {
                #expect(response.text("status") == "waiting")
                response = try await client.pageRequest("approve",binding:page,fields:["approval":.string("approval"),"allow":.bool(true)])
            }
            var output = try #require(response["data"])
            let visible = try client.consumeFilePreview(&output,action:action,page:page,submittedEpoch:epoch)
            guard case .text("A123") = visible.content else { Issue.record(); return }
            #expect(output["preview"] == nil && !output.prettyJSON.contains("A123"))
            #expect(output["name"] == sample["name"])
            for extra in ["handle","file","transfer"] {
                var invalid = sample.updating(extra,.string("untrusted"))
                #expect(throws:ServerError.self) {
                    try client.consumeFilePreview(&invalid,action:action,page:page,submittedEpoch:epoch)
                }
            }
            client.invalidate()
            #expect(!client.isDrivePreview(action,page:page))
            #expect(throws:(any Error).self) {
                try client.consumeFilePreview(&output,action:action,page:page,submittedEpoch:epoch)
            }
        }
    }

    @Test func missingScopeAndUnknownActionCannotOpenAProjection() async throws {
        let (client,page) = try await setup(.onedrive,granted:false)
        #expect(!client.storageRead(action,page:page))
        for input in [action,action.updating("operation",.string("fake"))] {
            var output = sample
            #expect(throws:ServerError.self) {
                try client.consumeFilePreview(&output,action:input,page:page,submittedEpoch:client.epoch)
            }
        }
    }

    @Test func webDAVPreviewIsOnlyOfferedOnTheCurrentReadableFile() async throws {
        let row = ComponentJSON.object(["name":.string("report.txt"),"path":.string("Work/report.txt"),
            "kind":.string("file"),"code":.number(200),"size":.number(123),"etag":.string("\"v1\"")])
        let fields = ComponentJSON.object(["path":.string("Work")])
        for granted in [true,false] {
            let (client,page) = try await setup(.webdav,granted:granted,remote:true)
            let storage = try #require(client.storageContext(page))
            func offered(_ value: ComponentJSON, path: String = "Work") -> Bool {
                let listing = ComponentJSON.object(["status":.string("partial"),"path":.string(path),"items":.array([value])])
                return storage.canPreviewWebDAV(value,listing:listing,fields:fields)
            }
            #expect(offered(row) == granted)
            #expect(!offered(row,path:"Other"))
            for (key,value) in ["kind":ComponentJSON.string("folder"),"code":.number(403),
                               "etag":.string("W/\"v1\""),"size":.number(131073),"path":.string("Work/b.txt")] {
                #expect(!offered(row.updating(key,value)))
            }
        }
    }

    @Test func webDAVRemotePreviewRequiresReadAndCannotGrantSave() async throws {
        let remote = action.updating("operation",.string("previewfile"))
        for granted in [true,false] {
            let (client,page) = try await setup(.webdav,granted:granted,remote:true)
            #expect(client.isDrivePreview(remote,page:page))
            #expect(client.storageRead(remote,page:page) == granted)
            var output = sample
            if granted {
                _ = try client.consumeFilePreview(&output,action:remote,page:page,submittedEpoch:client.epoch)
                #expect(output["preview"] == nil && output["file"] == nil && !output.prettyJSON.contains("A123"))
            } else {
                #expect(throws:ServerError.self) {
                    try client.consumeFilePreview(&output,action:remote,page:page,submittedEpoch:client.epoch)
                }
            }
        }
    }

    @Test func webDAVKeepsOnlyStagedDescriptorForExplicitSave() async throws {
        let (client,page) = try await setup(.webdav)
        #expect(!client.isDrivePreview(action,page:page) && client.nativeFileAction(action,page:page) == "preview")
        let file = sample.updating("preview",nil).updating("handle",.string(String(repeating:"a",count:64)))
            .updating("digest",.string(String(repeating:"b",count:64)))
        var output = sample.updating("file",file)
        _ = try client.consumeFilePreview(&output,action:action,page:page,submittedEpoch:client.epoch)
        #expect(output["preview"] == nil && output["file"] == file)
        var form = ComponentActionForm()
        form.result = output
        let save = ComponentJSON.object(["id":.string("save"),"input":.object(["handle":.string("$result.file")])])
        #expect(try form.begin(save,row:.null,data:[:])["handle"] == file)
        #expect(form.result == nil)
    }
}

extension ComponentStoragePreviewTests {
    @Test func webDAVDisplayNeedsTheCurrentServiceGrant() async throws {
        let (client,page) = try await setup(.webdav,remote:true)
        #expect(client.webDAVOperations(page) == ["previewfile"])
        #expect(client.webDAVOperations(page.updating("connectorVersion",.number(2))).isEmpty)
        client.invalidate()
        #expect(client.webDAVOperations(page).isEmpty)
        let (other,drive) = try await setup(.onedrive)
        #expect(other.webDAVOperations(drive).isEmpty)
    }

    @Test func webDAVColumnsLocalizeOnlyFixedFieldsOfMatchingOperations() throws {
        let source = ComponentJSON.object(["id":.string("recent"),"operation":.string("snapshot")])
        let list = ComponentJSON.object(["source":.string("recent"),"type":.string("list"),
                                        "fields":.array(["name","status","kind"].map(ComponentJSON.string))])
        let save = ComponentJSON.object(["id":.string("export"),"operation":.string("save")])
        let receipt = ComponentJSON.object(["type":.string("result"),"action":.string("export"),
                                           "fields":.array([.string("status")])])
        let spec = ComponentJSON.object(["presentationVersion":.number(4),"title":.string("Files"),
            "dataSources":.array([source]),"actions":.array([save]),"layout":.array([list,receipt])])
        let en = ComponentJSON.object(["ui.status.ok":.string("OK"),"ui.status.pending":.string("Pending"),
            "ui.kind.file":.string("File"),"ui.kind.private":.string("Hidden")])
        let zh = ComponentJSON.object(["ui.status.ok":.string("正常"),"ui.kind.file":.string("文件")])
        let page = try ComponentPage(spec,tables:["en":en,"zh-Hans":zh],preferences:["zh-Hans"])
        func column(_ key:String, _ node:ComponentJSON, _ authorized:Set<String>) -> PageColumn {
            let labels = page.resultLabels(for:node,actionID:"export",connector:nil,webDAVOperations:authorized)
            return PageColumn(key,in:node,page:page,resultLabels:labels)
        }
        #expect(column("status",list,["snapshot"]).display(.string("ok")) == "正常")
        #expect(column("kind",list,["snapshot"]).display(.string("file")) == "文件")
        #expect(column("name",list,["snapshot"]).display(.string("file")) == "file")
        #expect(column("kind",list,["snapshot"]).display(.string("private")) == "private")
        #expect(column("kind",list,["browse"]).display(.string("file")) == "file")
        #expect(column("status",receipt,["save"]).display(.string("pending")) == "Pending")
        #expect(column("status",receipt,[]).display(.string("pending")) == "pending")
        #expect(page.resultLabels(for:receipt,actionID:"other",connector:nil,webDAVOperations:["save"]).isEmpty)
    }
}
