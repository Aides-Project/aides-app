import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct DriveSourceLabelTests {
    typealias J = ComponentJSON

    private func definition(_ profile: ComponentStorageProfile, widget: Bool = false) -> J {
        let id = J.string(profile.rawValue)
        let service = J.object(["id":.string(widget ? "recent":"browse"), "connection":id,
            "availability":.array([.string(widget ? "widget":"view")]),
            "execution":.object(["adapter":.string("host"),"version":.number(1),"capability":.string("service"),
                                 "action":.string("read"),"profile":.object(["id":id])])])
        let list = J.object(["id":.string("list"),"availability":.array([.string("view")]),
            "execution":.object(["adapter":.string("host"),"version":.number(1),
                                 "capability":.string("file"),"action":.string("list")])])
        return .object(["connections":.array([.object(["id":id,"origin":.string(profile.origin)])]),
                        "operations":.array([service,list])])
    }

    @Test(arguments: ["connector", "connectors"])
    func offlineFixturePreservesDataAndTranslatesOnlyDeclaredEnums(root: String) throws {
        let minimum = root == "connector" ? "0.8.1" : HostCapability.widgetsAndConnectorsMinimum
        for profile in [ComponentStorageProfile.googledrive,.onedrive] {
            let folder = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
            defer { try? FileManager.default.removeItem(at:folder) }
            func write(_ file: String, _ value: J) throws {
                let url = folder.appending(path:file)
                try FileManager.default.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
                try JSONEncoder().encode(value).write(to:url)
            }
            let sources = ["browse","list","other"].map { J.object(["id":.string($0),"operation":.string($0)]) }
            let view = J.object(["presentationVersion":.number(4),"title":.string("Drive"),
                "dataSources":.array(sources),"layout":.array([.object(["type":.string("list"),
                "source":.string("browse"),"fields":.array(["status","type","title"].map(J.string))])])])
            let page = J.object(["entry":.string("views/check.json"),
                                 "requires":.array([.string("connector:" + profile.rawValue)])])
            let connector = J.object(["id":.string(profile.rawValue),"entry":.string(root + "/check.json")])
            try write("component.json",.object(["minAidesVersion":.string(minimum),"views":.array([page]),
                                                "connectors":.array([connector])]))
            try write("views/check.json",view)
            try write(root + "/check.json",definition(profile))
            try write("locales/en.json",.object(["ui.status.ok":.string("OK"),"ui.status.partial":.string("Partial"),
                "ui.type.file":.string("File"),"ui.type.folder":.string("Folder"),"ui.type.custom":.string("Other"),
                "ui.kind.external":.string("Selected file")]))
            try write("locales/zh-Hans.json",.object(["ui.status.ok":.string("正常"),"ui.type.file":.string("文件"),
                "ui.type.folder":.string("文件夹"),"ui.kind.external":.string("所选文件")]))
            let row = J.object(["status":.string("ok"),"type":.string("file"),"title":.string("file")])
            try write("sample.json",.object(["browse":row]))
            let args = ["--component-preview",folder.appending(path:"views/check.json").path,
                        "--component-language","zh-Hans","--fixture",folder.appending(path:"sample.json").path]
            guard try ComponentVersion.supports(minimum) else {
                #expect(throws: StorageError.self) { try ComponentPreview.Fixture(arguments: args) }
                continue
            }
            let fixture = try ComponentPreview.Fixture(arguments:args)
            let labels = try #require(fixture.driveLabels)
            #expect(fixture.displayData == ["browse":row] && fixture.webDAVOperations.isEmpty)
            func display(_ key:String, _ value:String, source:String = "browse") -> String {
                let node = J.object(["source":.string(source)])
                return PageColumn(key,in:node,page:fixture.page,resultLabels:labels.labels(for:node,page:fixture.page))
                    .display(.string(value))
            }
            #expect(display("status","ok") == "正常")
            #expect(display("status","partial") == "Partial")
            #expect(display("type","file") == "文件")
            #expect(display("type","folder") == "文件夹")
            #expect(display("title","file") == "file")
            #expect(display("type","custom") == "custom")
            #expect(display("kind","external") == "external")
            #expect(display("kind","external",source:"list") == "所选文件")
            #expect(display("status","ok",source:"list") == "ok")
            #expect(display("type","file",source:"other") == "file")
            for mode in ["denied","empty","error"] {
                let preview = try ComponentPreview.Fixture(arguments:args + ["--state",mode])
                #expect(preview.data.isEmpty && preview.displayData.isEmpty)
            }
        }
    }

    @Test func explicitDependencyAndHostReadAreRequired() throws {
        let path = "views/files.json"
        var files = ["component.json": Data(#"{"views":[{"entry":"views/files.json","optionalRequires":["connector:googledrive"]}],"connectors":[{"id":"googledrive","entry":"connector/drive.json"}]}"#.utf8),
                     "connector/drive.json":try JSONEncoder().encode(definition(.googledrive))]
        let linked = try #require(StoragePreviewConnector(entry:path,files:files))
        #expect(StoragePreviewConnector(entry:"views/unlinked.json",files:files) == nil)
        files["connectors/drive.json"] = files["connector/drive.json"]
        #expect(StoragePreviewConnector(entry:path,files:files) == nil)
        files["connectors/drive.json"] = nil
        files["component.json"] = Data(#"{"views":[{"entry":"views/files.json","requires":["connector:googledrive","connector:googledriveagent"]}],"connectors":[{"id":"googledrive","entry":"connector/drive.json"}]}"#.utf8)
        #expect(StoragePreviewConnector(entry:path,files:files) == nil)
        let spec = linked.definition
        let service = try #require(spec.items("operations").first)
        let wrongOrigin = J.object(["id":.string("googledrive"),"origin":.string("https://example.invalid")])
        #expect(DriveSourceLabels(id:linked.id,definition:spec.updating("connections",.array([wrongOrigin])),caller:"view") == nil)
        #expect(DriveSourceLabels(id:"googledriveagent",definition:spec,caller:"view") == nil)
        #expect(DriveSourceLabels(id:"onedrive",definition:spec,caller:"view") == nil)
        #expect(DriveSourceLabels(id:"googledrive",definition:spec,caller:"widget") == nil)
        let exec = try #require(service["execution"])
        for op in [service.updating("availability",.array([.string("agent")])),
                   service.updating("connection",.string("googledriveagent")),
                   service.updating("execution",exec.updating("action",.string("create"))),
                   service.updating("execution",exec.updating("profile",.object(["id":.string("cloud")]))),
                   service.updating("execution",exec.updating("version",.number(2))),
                   service.updating("execution",exec.updating("adapter",.string("script")))] {
            #expect(DriveSourceLabels(id:linked.id,definition:spec.updating("operations",.array([op])),caller:linked.caller) == nil)
        }
    }
}

extension DriveSourceLabelTests {
    @Test func widgetNeedsCurrentGrantWithoutReceivingViewActions() async throws {
        let area = UUID()
        let profile = ComponentStorageProfile.onedrive
        let base = J.object(["area":.string(area.uuidString),"installation":.string("I"),
                             "version":.number(1),"enabled":.bool(true)])
        let widget = base.updating("id",.string("W")).updating("kind",.string("widget"))
            .updating("connector",.string("C")).updating("connectorVersion",.number(1))
        let connector = base.updating("id",.string("C")).updating("kind",.string("connector"))
            .updating("entry",.string(profile.rawValue)).updating("connection",.string("A"))
            .updating("resources",.array([.string("D/F")])).updating("operations",.array([.string("recent")]))
        let account = J.object(["id":.string("A"),"installation":.string("I"),"origin":.string(profile.origin),
            "entry":.string(profile.rawValue),"declaration":.string(profile.rawValue),"method":.string(profile.method),
            "scopes":.array([.string(profile.required)])])
        let spec = definition(profile,widget:true)
        let package = J.object(["id":.string("I"),"connectors":.object(["onedrive":spec])])
        for (binding,user,allowed) in [(connector,account,true),(connector.updating("operations",.array([])),account,false),
            (connector.updating("connection",nil),account.updating("id",nil),false),
            (connector.updating("version",.number(2)),account,false),(connector,account.updating("scopes",.array([])),false),
            (connector.updating("resources",.array([.string("D/root")])),account,false)] {
            let catalog = J.object(["revision":.number(1),"installations":.array([package]),
                "connections":.array([user]),"bindings":.array([widget,binding])])
            let client = ComponentClient(area:area) { request in
                try #require(request["action"] == .string("catalog"))
                return catalog
            }
            await client.refresh()
            #expect((client.driveWidgetLabels(widget) != nil) == allowed)
            #expect(client.driveActions(widget) == nil && client.storageContext(widget) == nil)
            client.invalidate()
            #expect(client.driveWidgetLabels(widget) == nil)
        }
    }
}
