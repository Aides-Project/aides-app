#if DEBUG
import AidesCore
import CoreGraphics
import Foundation
import Testing
@testable import AidesDesktop

extension ComponentFileCopyLoopbackTests {
    func exercisePDF(source: URL, output: URL, grants: URL, admin: ComponentClient,
                     view: ComponentClient, local: ServerClient, remote: ServerClient, workspace: UUID,
                     area: UUID, host: UUID, installation: JSON) async throws {
        let url = source.appending(path:"Résumé-报告.pdf")
        var rect = CGRect(x:0,y:0,width:140,height:180)
        let pdf = try #require(CGContext(url as CFURL,mediaBox:&rect,nil))
        pdf.beginPDFPage(nil)
        pdf.fill(CGRect(x:10,y:20,width:30,height:40))
        pdf.endPDFPage()
        pdf.closePDF()
        let original = try Data(contentsOf:url)
        let token = UUID()
        let grant = ComponentFileGrant(pin:try ComponentFilePin.choose(source,directory:true),actions:["list","read"],
            resource:"source",installation:try #require(installation.stringValue),area:area,entry:"pdf",binding:nil)
        try JSONEncoder().encode(grant).write(to:grants.appending(path:token.uuidString+".file-grant"))
        func edit(_ action:String,_ fields:[String:JSON]) async throws {
            _ = try await admin.change(action,fields,at:try #require(admin.revision))
        }
        try await edit("bind",["binding":.object(["area":.string(area.uuidString),"installation":installation,
            "kind":.string("connector"),"entry":.string("pdf"),"resources":.array([.string("source")]),
            "operations":.array([.string("files"),.string("inspect")]),
            "fileTokens":.object(["source":.string(token.uuidString)])])])
        let connector = try #require(admin.bindings.first { $0.text("kind") == "connector" })
        try await edit("bind",["binding":.object(["area":.string(area.uuidString),"installation":installation,
            "kind":.string("view"),"entry":.string("pages"),"connector":.string(connector.fieldID)])])
        await view.refresh(force:true)
        #expect(view.installations.count == 1)
        let binding = try #require(view.pages("view").first)
        let response = try await view.pageRequest("page",binding:binding)
        let page = try ComponentPage(try #require(response["page"]),tables:view.installations.first?["locales"]?.objectValue ?? [:])
        let files = try #require(page.sources.first)
        var state = try #require(page.content["state"])
        func invoke(_ operation:JSON,automatic:Bool) async throws -> JSON {
            let input = try ComponentPage.parameters(operation,state:state,row:.null)
            let output = try await view.pageRequest("invoke",binding:binding,fields:[
                "operation":.string(operation.text("operation")),"source":.string(operation.fieldID),"input":input,
                "requestID":.string(UUID().uuidString),"readOnly":.bool(automatic)])
            return try #require(output["data"])
        }
        let listing = try await invoke(files,automatic:true)
        let lease = try #require(view.locationGrant(files,view:binding,listing:listing,workspace:workspace,host:host))
        let picker = PageLocationPicker(lease,valid:{ view.epoch == lease.epoch }) { call in
            try await remote.post(["file-locations"],body:call)
        }
        await picker.load()
        picker.search = "resume"
        let item = try #require(picker.visible.first)
        #expect(picker.visible.count == 1 && item.name == url.lastPathComponent)
        let request = try lease.selection(item,in:try #require(picker.directory))
        let other: FileLocationReply = try await local.post(["file-locations"],body:request)
        #expect(other.status == .denied && other.selection == nil)
        let pick = try #require(await picker.choose(item))
        state = state.updating("fileA",pick.row["handle"])
        let result = try await invoke(try #require(page.action("checka")),automatic:false)
        #expect(result["pageCount"]?.intValue == 1 && result.items("pages").first?["page"]?.intValue == 1)
        try await edit("remove",["binding":.string(binding.fieldID)])
        #expect(await picker.choose(item) == nil)
        #expect(picker.visible.isEmpty)
        #expect(try Data(contentsOf:url) == original)
        #expect(try FileManager.default.contentsOfDirectory(atPath:output.path).isEmpty)
    }
}
#endif
