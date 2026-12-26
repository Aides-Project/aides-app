import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct EcoPaperUITests {
    let area = UUID()
    let connection = UUID().uuidString
    let installation = UUID().uuidString
    let tag = ComponentJSON.string("73")
    let names = ["count","search","versions","preview","compare","update","upload","task","read","list"]

    func strings(_ values: [String]) -> ComponentJSON { .array(values.map(ComponentJSON.string)) }

    var account: ComponentJSON {
        .object(["id":.string(connection), "installation":.string(installation), "entry":.string("paperless"),
                 "origin":.string("https://paperless.invalid"), "name":.string("Archive"), "method":.string("token"),
                 "declaration":.string("paperless"), "serviceOperations":strings(Array(names.dropLast(2))),
                 "scopes":strings(["documents.read","documents.preview","documents.edit","documents.upload"])])
    }

    var definition: ComponentJSON {
        let operations = names.map { name -> ComponentJSON in
            let file = ["list","read"].contains(name)
            let action = file ? name : name == "upload" ? "create" : name == "update" ? "update" : "read"
            let execution = ComponentJSON.object(["adapter":.string("host"),"version":.number(1),
                "capability":.string(file ? "file" : "service"), "action":.string(action)])
                .updating("profile",file ? nil : .object(["id":.string("paperless")]))
            let callers = name == "count" ? ["widget","view"] : name == "search" ? ["view","agent"] : ["view"]
            return ComponentJSON.object(["id":.string(name),"execution":execution,"availability":strings(callers),
                "effects":strings(file ? ["read"] : [action,"outbound"]),"resources":strings(["tag"]),
                "output":.object(["properties":.object(["preview":.object(["type":.string("object")])])])])
                .updating("connection",file ? nil : .string("paperless"))
        }
        return .object(["connections":.array([.object(["id":.string("paperless"),"origin":.string("https://paperless.invalid")])]),
                        "resources":.array([.object(["type":.string("directory"),"id":.string("tag")])]),
                        "operations":.array(operations)])
    }

    var binding: ComponentJSON {
        .object(["kind":.string("connector"),"id":.string("connector"),"area":.string(area.uuidString),
                 "installation":.string(installation),"version":.number(1),"entry":.string("paperless"),
                 "connection":.string(connection),"operations":strings(names),"resources":.array([tag]),
                 "fileSelections":.object(["source":.object(["resource":tag,"actions":strings(["read"])])]),
                 "enabled":.bool(true)])
    }

    @Test func oneTagAndApprovedTokenOnly() throws {
        let service = try #require(ServiceResourceSelection(connector:definition,entry:"paperless",installation:installation))
        #expect(service.resourceOperations == Set(names))
        #expect(service.permitted(account) == Set(names))
        #expect(service.valid(binding,account:account))
        #expect(service.validID("2147483647"))
        #expect(!service.valid(binding.updating("resources",strings(["2","3"])),account:account))
        for bad in ["", " 1", "01", "0", "+1", "-1", "2.0", "١", "2147483648", "tags/1"] {
            #expect(!service.validID(bad))
        }
        for key in ["installation","method","origin","id","entry","declaration","serviceOperations","scopes"] {
            #expect(service.permitted(account.updating(key,nil)).isEmpty)
        }
        #expect(service.permitted(account.updating("serviceOperations",strings(["count"]))) == ["count"])
        #expect(service.permitted(account.updating("scopes",strings(["documents.read"]))) == ["search","versions","count"])
        #expect(service.switching(binding,to:UUID().uuidString).strings("operations").isEmpty)
    }

    @Test func uploadRequiresSeparateSourceGrant() {
        var files = ComponentFileChoices()
        #expect(ServiceUploadSelection.validFiles(binding,files:files,allowed:Set(names)))
        #expect(!ServiceUploadSelection.validFiles(binding,files:files,allowed:["count"]))
        #expect(!ServiceUploadSelection.hasSource(binding.updating("resources",strings(["74"]))))
        for actions in [["list"],["read","transfer"],["read","create"],["read","delete"]] {
            let source = ComponentJSON.object(["resource":tag,"actions":strings(actions)])
            #expect(!ServiceUploadSelection.hasSource(binding.updating("fileSelections",.object(["source":source]))))
        }
        ServiceUploadSelection.clearFiles(binding,files:&files)
        #expect(files.removed == ["source"])
        #expect(!ServiceUploadSelection.chosen(binding,files:files))
        #expect(ServiceUploadSelection.validFiles(binding,files:files,allowed:["count"]))
    }
}

extension EcoPaperUITests {
    @Test func wordpressMediaAndCanvaExportStaySeparate() throws {
        for entry in ["wordpress","canva"] {
            let json = definition.prettyJSON.replacingOccurrences(of:"paperless",with:entry)
                .replacingOccurrences(of:"\"tag\"",with:"\"service\"")
            let connector = try JSONDecoder().decode(ComponentJSON.self,from:Data(json.utf8))
            let service = try #require(ServiceResourceSelection(connector:connector,entry:entry,installation:installation))
            #expect(service.resourceOperations.contains("list"))
            #expect(service.uploadSource == (entry == "wordpress"))
            guard entry == "wordpress" else { continue }
            #expect(service.validID("123456789012345"))
            #expect(!service.validID("1234567890123456"))
            #expect(!service.validID("000123"))
            let user = account.updating("entry",.string(entry)).updating("declaration",.string(entry))
                .updating("origin",.string("https://wordpress.invalid")).updating("method",.string("appPassword"))
                .updating("scopes",strings(["posts.read","media.upload"]))
                .updating("serviceOperations",strings(["upload"]))
            #expect(service.permitted(user) == ["list","read","upload"])
            #expect(service.permitted(user.updating("scopes",strings(["posts.read"]))).isEmpty)
        }
    }
}

extension EcoPaperUITests {
    private var preview: ComponentJSON {
        .object(["name":.string("document.pdf"), "size":.number(48), "kind":.string("staged"),
                 "mediaType":.string("application/pdf"),
                 "preview":.object(["type":.string("bitmap"),"width":.number(1),"height":.number(1),
                                     "pages":.number(5),"page":.number(2),"rgbx":.string("AQIDAA==")])])
    }

    private var action: ComponentJSON { .object(["id":.string("preview"),"operation":.string("preview")]) }

    private func setup(_ source: ComponentJSON, _ user: ComponentJSON,
                       entry: String = "archive") async -> (ComponentClient,ComponentJSON) {
        let view = ComponentJSON.object(["kind":.string("view"),"id":.string("view"),"entry":.string(entry),
            "area":.string(area.uuidString),"installation":.string(installation),"connector":.string("connector"),
            "connectorVersion":.number(1),"version":.number(1),"enabled":.bool(true)])
        let package = ComponentJSON.object(["id":.string(installation),"manifest":.object(["id":.string("paperless")]),
                                            "connectors":.object(["paperless":definition])])
        let catalog = ComponentJSON.object(["revision":.number(1),"installations":.array([package]),
            "connections":.array([user]),"bindings":.array([view,source])])
        let sample = preview
        let client = ComponentClient(area:area) { request in
            switch request["action"]?.stringValue {
            case "catalog": return catalog
            case "invoke": return .object(["status":.string("waiting"),"approval":.string("review"),"summary":.string("Preview")])
            case "approve": return .object(["status":.string("ok"),"data":sample])
            default: throw ServerError.invalidResponse
            }
        }
        await client.refresh()
        return (client,view)
    }

    @Test func originalOrArchiveIsAnEphemeralBitmapOnly() async throws {
        let (client,view) = await setup(binding.updating("fileSelections",nil),account)
        #expect(client.isDrivePreview(action,page:view))
        #expect(client.storageRead(action,page:view))
        let epoch = client.epoch
        let waiting = try await client.pageRequest("invoke",binding:view,fields:["operation":.string("preview")])
        let result = try await client.pageRequest("approve",binding:view,fields:["approval":waiting["approval"] ?? .null,"allow":.bool(true)])
        var output = try #require(result["data"])
        let item = try client.consumeFilePreview(&output,action:action,page:view,submittedEpoch:epoch)
        guard case .thumbnail(_,2,5) = item.content else { Issue.record(); return }
        #expect(output["preview"] == nil && !output.prettyJSON.contains("AQIDAA=="))
        for key in ["handle","file","transfer","other"] {
            var extra = preview.updating(key,.string("hidden"))
            #expect(throws:ServerError.self) {
                try client.consumeFilePreview(&extra,action:action,page:view,submittedEpoch:epoch)
            }
        }
        client.invalidate()
        var late = preview
        #expect(throws:CancellationError.self) {
            try client.consumeFilePreview(&late,action:action,page:view,submittedEpoch:epoch)
        }
    }

    @Test func revocationAndCrossAccountRowsCannotOpenThePreview() async throws {
        let cases = [(binding,account.updating("serviceOperations",strings(["search"]))),
                     (binding,account.updating("scopes",strings(["documents.read"]))),
                     (binding,account.updating("id",.string(UUID().uuidString))),
                     (binding.updating("operations",strings(["search"])),account),
                     (binding.updating("version",.number(2)),account),
                     (binding.updating("resourcePurposes",.object(["74":strings(["display"])])),account),
                     (binding.updating("dataPurposes",strings(["localModel"])),account)]
        for (source,user) in cases {
            let (client,view) = await setup(source,user)
            #expect(!client.storageRead(action,page:view))
            var output = preview
            #expect(throws:ServerError.self) {
                try client.consumeFilePreview(&output,action:action,page:view,submittedEpoch:client.epoch)
            }
        }
    }

    @Test func sourceListSkippedUntilFileAndUploadGrantsAgree() async throws {
        for granted in [false,true] {
            let (client,view) = await setup(granted ? binding : binding.updating("fileSelections",nil), account,entry:"import")
            let access = try #require(client.serviceDocuments(view))
            #expect(access.permitsSource(.object(["operation":.string("count")])))
            #expect(access.permitsSource(.object(["operation":.string("list")])) == granted)
            #expect(!access.permitsSource(action))
            #expect(access.allowed.contains("upload") == granted)
        }
    }
}

extension EcoPaperUITests {
    private func actionPage(_ actions: [ComponentJSON]) throws -> ComponentPage {
        try ComponentPage(.object(["title":.string("Archive"),"actions":.array(actions),
            "layout":.array([.object(["type":.string("text"),"text":.string("Files")])])]))
    }

    @Test func currentRowAndRequestedRevisionAreBothPinned() async throws {
        let (client,view) = await setup(binding,account)
        let access = try #require(client.serviceDocuments(view))
        let operation = action.updating("input",.object(["resource":.string("$data.search.resource"),
            "version":.string("$row.version"),"id":.string("$row.id"),"revision":.string("$state.revision"),
            "original":.string("$state.original"),"page":.string("$state.previewPage")]))
        let page = try actionPage([operation])
        let row = ComponentJSON.object(["id":.number(4),"version":.string("current"),"title":.string("Invoice")])
        let data = ["search":ComponentJSON.object(["resource":tag,"items":.array([row])])]
        var form = ComponentActionForm()
        form.fields = .object(["revision":.string("11"),"original":.bool(false),"previewPage":.number(2)])
        let input = try access.request(operation,row:row,data:data,page:page,form:&form)
        #expect(input["revision"] == .string("11") && input["original"] == .bool(false))
        for other in [row.updating("id",.number(3)),row.updating("version",.string("old"))] {
            #expect(throws:ComponentPage.Invalid.self) {
                try access.request(operation,row:other,data:data,page:page,form:&form)
            }
        }
        form.fields = form.fields.updating("revision",.string("011"))
        #expect(throws:ComponentPage.Invalid.self) {
            try access.request(operation,row:row,data:data,page:page,form:&form)
        }
    }

    @Test func uploadReviewCannotBeReusedForAnotherFileOrCategory() async throws {
        let (client,view) = await setup(binding,account,entry:"import")
        let access = try #require(client.serviceDocuments(view))
        let read = ComponentJSON.object(["id":.string("read"),"operation":.string("read"),
            "input":.object(["handle":.string("$row.handle")])])
        let upload = ComponentJSON.object(["id":.string("upload"),"operation":.string("upload"),
            "input":.object(["resource":.string("$data.count.resource"),"handle":.string("$result.handle"),
                             "name":.string("$result.name"),"digest":.string("$result.digest")])])
        let page = try actionPage([read,upload])
        let row = ComponentJSON.object(["name":.string("invoice.pdf"),"handle":.string(String(repeating:"a",count:64))])
        let other = row.updating("handle",.string(String(repeating:"b",count:64)))
        let listing = ComponentJSON.object(["items":.array([row,other])])
        var form = ComponentActionForm()
        for (selected,category) in [(row,tag),(other,tag),(row,.string("74"))] {
            let data = ["count":ComponentJSON.object(["resource":category]),"list":listing]
            _ = try access.request(read,row:row,data:data,page:page,form:&form)
            form.result = row.updating("digest",.string(String(repeating:"f",count:64)))
            if selected == row && category == tag {
                let input = try access.request(upload,row:selected,data:data,page:page,form:&form)
                #expect(input["handle"] == row["handle"])
            }
            #expect(throws:ComponentPage.Invalid.self) {
                try access.request(upload,row:selected,data:data,page:page,form:&form)
            }
            #expect(form.result == nil)
        }
    }
}

extension EcoPaperUITests {
    @Test func missingDestinationSuppressesLocalListAndExplainsRecovery() async throws {
        let source = binding.updating("operations",strings(names.filter { $0 != "count" }))
        let (client,view) = await setup(source,account,entry:"import")
        let access = try #require(client.serviceDocuments(view))
        #expect(access.allowed.isDisjoint(with:["read","list","upload"]))
        #expect(access.notice(on:view) != nil)
        #expect(L10n.lookup("Paperless category tag ID",language:.simplifiedChinese) == "Paperless 分类标签 ID")
    }

    @Test func pendingTaskStaysOnItsOriginalRowUntilExplicitResume() async throws {
        let (client,view) = await setup(binding,account,entry:"import")
        let access = try #require(client.serviceDocuments(view))
        let resume = ComponentJSON.object(["id":.string("resume"),"operation":.string("task"),
            "input":.object(["resource":.string("$data.count.resource"),"reference":.string("$state.reference")])])
        let task = ComponentJSON.object(["id":.string("task"),"operation":.string("task"),
            "input":.object(["resource":.string("$data.count.resource"),"reference":.string("$result.reference")])])
        let page = try actionPage([task,resume])
        let data = ["count":ComponentJSON.object(["resource":tag])]
        var form = ComponentActionForm()
        form.fields = .object(["reference":.string("request")])
        let row = ComponentJSON.object(["name":.string("invoice.pdf"),"handle":.string("first")])
        _ = try form.begin(task.updating("input",nil),row:row,data:data,page:page)
        for attempt in 1...3 {
            form.result = .object(["reference":.string("request"),"status":.string("pending")])
            if attempt < 3 {
                let selected = try access.request(task,row:row,data:data,page:page,form:&form)
                #expect(selected["reference"] == .string("request"))
            } else {
                #expect(throws:ComponentPage.Invalid.self) {
                    try access.request(task,row:row.updating("handle",.string("second")),data:data,page:page,form:&form)
                }
            }
        }
        let restored = try access.request(resume,row:.null,data:data,page:page,form:&form)
        #expect(restored["reference"] == .string("request"))
    }
}
