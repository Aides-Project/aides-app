import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct EcoImmichUITests {
    let area = UUID()
    let connection = UUID().uuidString
    let installation = UUID().uuidString
    let user = UUID().uuidString.lowercased()
    let album = UUID().uuidString.lowercased()
    let destination = UUID().uuidString.lowercased()
    var pair: String { user + "/" + album }
    var root: String { pair + "/" + destination }
    let names = ["browse","preview","metadata","create","add","remove","upload","download","list","read"]
    let scopes = ["albums.read","assets.view","metadata.model","albums.create","albums.add","albums.remove",
                  "assets.upload","assets.download"]

    func strings(_ ids: [String]) -> ComponentJSON { .array(ids.map(ComponentJSON.string)) }

    var account: ComponentJSON {
        .object(["id":.string(connection),"installation":.string(installation),"entry":.string("immich"),
            "declaration":.string("immich"),"method":.string("token"),"origin":.string("https://immich.invalid"),
            "scopes":strings(scopes),"serviceOperations":strings(Array(names.dropLast(2)))])
    }

    func operation(_ name: String) -> ComponentJSON {
        let local = name == "list" || name == "read"
        let action = local ? name : ["upload","create","download"].contains(name) ? "create" :
            ["add","remove"].contains(name) ? "update" : "read"
        let execution = ComponentJSON.object(["adapter":.string("host"),"version":.number(1),
            "capability":.string(local ? "file" : "service"),"action":.string(action)])
            .updating("profile",local ? nil : .object(["id":.string("immich")]))
        return ComponentJSON.object(["id":.string(name),"execution":execution,"resources":strings(["album"]),
            "availability":strings([name == "metadata" ? "agent" : "view"]),
            "effects":strings(local ? ["read"] : [action,"outbound"]),
            "output":.object(["properties":.object(["preview":.object(["type":.string("object")])])])])
            .updating("connection",local ? nil : .string("immich"))
    }

    var definition: ComponentJSON {
        .object(["connections":.array([.object(["id":.string("immich"),"origin":.string("https://immich.invalid")])]),
                 "resources":.array([.object(["id":.string("album"),"type":.string("directory")])]),
                 "operations":.array(names.map(operation))])
    }

    var binding: ComponentJSON {
        .object(["kind":.string("connector"),"id":.string("connector"),"area":.string(area.uuidString),
            "installation":.string(installation),"entry":.string("immich"),"version":.number(1),
            "enabled":.bool(true),"connection":.string(connection),"resources":strings([root]),"operations":strings(names),
            "fileSelections":.object(["source":.object(["resource":.string(root),"actions":strings(["read"])]),
                                      "output":.object(["resource":.string(root),"actions":strings(["create"])])])])
    }

    @Test func singleRootHasTwoOrThreeDistinctCanonicalUUIDs() throws {
        let service = try #require(ServiceResourceSelection(connector:definition,entry:"immich",installation:installation))
        #expect(service.resourceOperations == Set(names))
        #expect(service.valid(binding,account:account))
        #expect(service.validID(pair))
        #expect(!service.valid(binding.updating("resources",strings([pair,root])),account:account))
        for value in ["",user,root.uppercased(),root + "/",pair + "/" + album,user + "/" + user,
                      user + "/00000000-0000-0000-0000-000000000000","https://" + pair," " + pair,root + "/x"] {
            #expect(!service.validID(value))
        }
        let next = service.switching(binding,to:UUID().uuidString)
        #expect(next.strings("operations").isEmpty && next.strings("resources").isEmpty && !next.flag("eligible"))
        #expect(!ImmichSelection.available(binding.updating("resources",strings([pair])),allowed:Set(names)).contains("add"))
        #expect(L10n.lookup("Immich user and album IDs",language:.simplifiedChinese) == "Immich 用户和相册 ID")
    }

    @Test func separateScopeAndCatalogChecks() throws {
        let service = try #require(ServiceResourceSelection(connector:definition,entry:"immich",installation:installation))
        #expect(service.permitted(account) == Set(names))
        #expect(service.permitted(nil).isEmpty)
        for key in ["installation","method","origin","entry","id","declaration","serviceOperations","scopes"] {
            #expect(service.permitted(account.updating(key,nil)).isEmpty)
        }
        for (index,scope) in scopes.enumerated() {
            #expect(ImmichSelection.label(scope) != nil)
            #expect(!service.permitted(account.updating("scopes",strings(scopes.filter { $0 != scope }))).contains(names[index]))
        }
        #expect(ComponentAccountDraft(scopeText:"assets.download").missingServiceScopes("immich") == ["albums.read"])
        let download = account.updating("serviceOperations",strings(["browse","download"]))
        #expect(service.permitted(download) == ["browse","list","download"])
        #expect(ImmichSelection.fileRoles(binding,allowed:service.permitted(download)) == ["output"])
        #expect(ImmichSelection.fileRoles(binding,allowed:service.permitted(account)) == ["source","output"])
    }

    @Test func independentLocalAndPairedFilesAreBoundToTheAlbum() throws {
        var files = ComponentFileChoices()
        let all = Set(names)
        #expect(ImmichSelection.validFiles(binding,files:files,allowed:all))
        let changed = binding.updating("resources",strings([pair]))
        #expect(!ImmichSelection.validFiles(changed,files:files,allowed:all))
        let invalid = ComponentJSON.object(["resource":.string(root),"actions":strings(["create","delete"])])
        #expect(!ImmichSelection.validFiles(binding.updating("fileSelections",.object(["output":invalid])),files:files,allowed:all))
        ServiceUploadSelection.clearFiles(binding,files:&files)
        #expect(files.removed == ["source","output"])
        #expect(ImmichSelection.available(binding,allowed:all,files:files).isDisjoint(with:ImmichSelection.transfers))
        let host = UUID(), device = UUID()
        for role in ["source","output"] {
            let scope = ResourceScope(target:host,binding:binding,purpose:role,folder:role == "output",
                                      actions:role == "output" ? ["create"] : ["read"])
            let token = scope.fields.updating("requester",.string(device.uuidString)).updating("status",.string("ready"))
                .updating("id",.string(UUID().uuidString)).updating("name",.string("Images"))
            files.accept(try ReadyResource(token,scope:scope,requester:device))
        }
        #expect(ImmichSelection.validFiles(binding,files:files,allowed:all))
        let payload = try files.applyRemote(to:binding,host:host,device:device)
        #expect(payload["fileTokens"]?.objectValue?.count == 2)
        #expect(throws:ServerError.self) { try files.applyRemote(to:changed,host:host,device:device) }
        #expect(throws:ServerError.self) { try files.applyRemote(to:binding,host:host,device:UUID()) }
    }
}

extension EcoImmichUITests {
    private func setup(_ source: ComponentJSON, _ user: ComponentJSON, entry: String = "immich",
                       component: String = "photos") async -> (ComponentClient,ComponentJSON) {
        let page = ComponentJSON.object(["id":.string("view"),"entry":.string(entry),"connector":.string("connector"),
            "kind":.string("view"),"installation":.string(installation),"area":.string(area.uuidString),
            "version":.number(1),"connectorVersion":.number(1),"enabled":.bool(true)])
        let package = ComponentJSON.object(["id":.string(installation),"manifest":.object(["id":.string(component)]),
            "connectors":.object(["immich":definition])])
        let catalog = ComponentJSON.object(["revision":.number(1),"installations":.array([package]),
            "connections":.array([user]),"bindings":.array([source,page])])
        let client = ComponentClient(area:area) { _ in catalog }
        await client.refresh()
        return (client,page)
    }

    @Test func previewNeedsLiveAlbumAccountAndDisplayButNoLocalFiles() async throws {
        let source = binding.updating("fileSelections",nil)
        let op = operation("preview")
        let (client,page) = await setup(source,account)
        #expect(client.canPreviewImmich(op,page:page))
        #expect(!client.canPreviewImmich(op.updating("availability",strings(["agent"])),page:page))
        #expect(!client.canPreviewImmich(operation("metadata"),page:page))
        client.invalidate()
        #expect(!client.canPreviewImmich(op,page:page))
        for (binding,connection) in [
            (source.updating("operations",strings(["preview"])),account),
            (source.updating("resourcePurposes",.object([pair:strings(["display"])])),account),
            (source.updating("dataPurposes",strings(["localModel"])),account),
            (source.updating("resources",strings([root,pair])),account),
            (source.updating("version",.number(2)),account),
            (source,account.updating("scopes",strings(["albums.read"]))),
            (source,account.updating("serviceOperations",strings(["browse"]))),
            (source,account.updating("id",.string(UUID().uuidString)))] {
            let (other,view) = await setup(binding,connection)
            #expect(!other.canPreviewImmich(op,page:view))
        }
        let (other,view) = await setup(source,account,component:"immich")
        #expect(!other.canPreviewImmich(op,page:view))
    }

    private var photo: ComponentJSON {
        .object(["id":.string(UUID().uuidString.lowercased()),"version":.string("sealed"),"editable":.bool(true),
                 "addable":.bool(true),"online":.bool(true)])
    }

    private func browse(_ item: ComponentJSON) -> ComponentJSON {
        .object(["resource":.string(root),"editable":.bool(true),"destination":.string("Holiday"),"items":.array([item])])
    }

    private func action(_ name: String, _ input: [String:String]) -> ComponentJSON {
        .object(["id":.string(name),"operation":.string(name),"input":.object(input.mapValues(ComponentJSON.string))])
    }

    private func page(_ actions: [ComponentJSON]) throws -> ComponentPage {
        try ComponentPage(.object(["title":.string("Album"),"actions":.array(actions),
            "layout":.array([.object(["type":.string("text"),"text":.string("Photos")])])]))
    }

    private var selection: [String:String] {
        ["resource":"$data.browse.resource","id":"$row.id","version":"$row.version"]
    }

    @Test func offlineReadOnlyAndChangedSelectionsFailBeforeInvocation() async throws {
        let (client,view) = await setup(binding,account)
        let access: ServiceDocumentAccess = try #require(client.serviceDocuments(view))
        #expect(access.allowed == ["browse","preview","add","remove","create"])
        #expect(!access.permitsSource(action("preview",selection)))
        #expect(!access.permitsSource(action("list",[:])))
        #expect(access.permitsSource(action("browse",[:])))
        let row = photo
        let actions = ["preview","add","remove"].map { action($0,selection) }
        let create = action("create",["resource":"$data.browse.resource","name":"$state.albumName"])
        let page = try page(actions + [create])
        var form = ComponentActionForm()
        form.fields = .object(["albumName":.string("Holiday")])
        let data = ["browse":browse(row)]
        let created = try access.request(create,row:.null,data:data,page:page,form:&form)
        #expect(created.text("name") == "Holiday")
        for item in actions {
            let current = try access.request(item,row:row,data:data,page:page,form:&form)
            #expect(current["id"] == row["id"])
            #expect(throws:ComponentPage.Invalid.self) {
                try access.request(item,row:row.updating("version",.string("old")),data:data,page:page,form:&form)
            }
            let blocked = row.updating(item.fieldID == "preview" ? "online" : "editable",.bool(false))
            #expect(throws:ComponentPage.Invalid.self) {
                try access.request(item,row:blocked,data:["browse":browse(blocked)],page:page,form:&form)
            }
        }
    }

    private var local: ComponentJSON {
        .object(["name":.string("旅行.HEIC"),"handle":.string(String(repeating:"a",count:64)),
                 "size":.number(123),"kind":.string("external")])
    }

    private var listing: ComponentJSON {
        .object(["directory":.string(String(repeating:"b",count:64)),
                 "items":.array([local,local.updating("name",.string("private.txt")),
                                 local.updating("size",.number(16_777_217))])])
    }

    @Test func listIsProjectedSeparatelyForEachFileRole() async throws {
        for role in ["source","output","none"] {
            let grants = ComponentJSON.object([:]).updating(role,binding["fileSelections"]?[role])
            let (client,view) = await setup(binding.updating("fileSelections",grants),account,entry:"transfer")
            let access: ServiceDocumentAccess = try #require(client.serviceDocuments(view))
            #expect(access.allowed.contains("upload") == (role == "source"))
            #expect(access.allowed.contains("download") == (role == "output"))
            #expect(access.permitsSource(action("list",[:])) == (role != "none"))
            #expect((access.notice(on:view) == nil) == (role != "none"))
            let shown = access.projection(listing,source:"list")
            #expect(shown.items("items") == (role == "source" ? [local] : []))
            #expect((shown["directory"] != nil) == (role == "output"))
            #expect(!client.canPreviewImmich(operation("preview"),page:view))
        }
    }

    @Test func uploadConsumesTheExactReviewAndDownloadPinsFolderAndName() async throws {
        let (client,view) = await setup(binding,account,entry:"transfer")
        let access: ServiceDocumentAccess = try #require(client.serviceDocuments(view))
        let row = photo
        let data = ["list":access.projection(listing,source:"list"),"browse":browse(row)]
        let read = action("read",["handle":"$row.handle"])
        let upload = action("upload",["resource":"$data.browse.resource","name":"$result.name",
                                      "digest":"$result.digest","handle":"$result.handle"])
        var fields = selection
        fields["directory"] = "$data.list.directory"
        fields["name"] = "$state.name"
        let download = action("download",fields)
        let page = try page([read,upload,download])
        var form = ComponentActionForm()
        _ = try access.request(read,row:local,data:data,page:page,form:&form)
        form.result = local.updating("digest",.string(String(repeating:"c",count:64)))
        let submitted = try access.request(upload,row:local,data:data,page:page,form:&form)
        #expect(submitted["handle"] == local["handle"])
        #expect(throws:ComponentPage.Invalid.self) {
            try access.request(upload,row:local,data:data,page:page,form:&form)
        }
        form.fields = .object(["name":.string("旅行.jpg")])
        let saved = try access.request(download,row:row,data:data,page:page,form:&form)
        #expect(saved["directory"] == listing["directory"])
        #expect(throws:ComponentPage.Invalid.self) {
            try access.validateImmich("download",input:saved.updating("directory",local["handle"]),row:row,data:data,fields:form.fields)
        }
        for name in ["../private.jpg",".hidden.jpg","photo.png","copy.jpg\n"] {
            form.fields = .object(["name":.string(name)])
            #expect(throws:ComponentPage.Invalid.self) {
                try access.request(download,row:row,data:data,page:page,form:&form)
            }
        }
    }
}
