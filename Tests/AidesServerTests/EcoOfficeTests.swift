import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoOfficeTests {
    @Test func exactRequestsAreHumanOnly() throws {
        for product in GoogleOfficeFile.allCases {
            if product.agent {
                #expect(throws:ComponentAdapterError.denied) { try WorkspaceOffice(profile:product.rawValue) }
                continue
            }
            let office = try WorkspaceOffice(profile:product.rawValue)
            let target = try ServiceEndpoint(official:office.origin)
            let batch = try office.batch(id:"Ab_C-1",target:target)
            #expect(batch.absoluteString == office.origin + office.collection + "/Ab_C-1:batchUpdate")
            let (_, metadata) = try office.drive(id:"Ab_C-1",exporting:false)
            #expect(metadata.host == "www.googleapis.com" && metadata.path == "/drive/v3/files/Ab_C-1")
            let parts = try #require(URLComponents(url:metadata,resolvingAgainstBaseURL:false))
            #expect(parts.queryItems == [.init(name:"fields",value:WorkspaceOffice.fields),
                                         .init(name:"supportsAllDrives",value:"true")])
            let (_, copy) = try office.drive(id:"Ab_C-1",exporting:true)
            #expect(copy.absoluteString == "https://www.googleapis.com/drive/v3/files/Ab_C-1/export?mimeType=" + office.mime)
            for bad in ["","root","Root","a:b","a/b","..","item%2fedit","file?alt=media",String(repeating:"A",count:201)] {
                #expect(throws:ComponentAdapterError.denied) { try office.batch(id:bad,target:target) }
                #expect(throws:ComponentAdapterError.denied) { try office.drive(id:bad,exporting:true) }
            }
        }
        #expect(throws:ComponentAdapterError.denied) { try WorkspaceOffice(profile:"googledrive") }
    }

    @Test func editDownloadAndVersionAreIndependent() throws {
        let office = try WorkspaceOffice(profile:"googledocs")
        func get(_ fields: [String:CJ], editing: Bool = false, saving: Bool = false) throws -> String {
            var data: [String:CJ] = [
                "id":.string("File"),"mimeType":.string(office.product.mime),"version":.string("101"),
                "isAppAuthorized":.bool(true),"trashed":.bool(false),
                "capabilities":.object(["canEdit":.bool(true),"canModifyContent":.bool(true),"canDownload":.bool(true)])]
            data.merge(fields) { _,new in new }
            let response = try ServiceResponse(status:200,headers:["content-type":"application/json"],
                                               body:JSONEncoder().encode(CJ.object(data)))
            return try office.version(response,id:"File",editing:editing,downloading:saving)
        }
        #expect(try get([:],editing:true,saving:true) == "101")
        for fields: [String:CJ] in [["id":.string("file")],["mimeType":.string(GoogleOfficeFile.slides.mime)],
                                    ["trashed":.bool(true)],["isAppAuthorized":.bool(false)],
                                    ["capabilities":.null],["version":.string("1.2")],["version":.int(12)],
                                    ["shortcutDetails":.object([:])]] {
            #expect(throws:ComponentAdapterError.denied) { try get(fields) }
        }
        let locked: [String:CJ] = ["capabilities":.object(["canEdit":.bool(true),"canModifyContent":.bool(false),
                                                         "canDownload":.bool(true)])]
        #expect(try get(locked,saving:true) == "101")
        #expect(throws:ComponentAdapterError.denied) { try get(locked,editing:true) }
        let restricted: [String:CJ] = ["capabilities":.object(["canEdit":.bool(true),"canModifyContent":.bool(true),
                                                             "canDownload":.bool(false)])]
        #expect(try get(restricted,editing:true) == "101")
        #expect(throws:ComponentAdapterError.denied) { try get(restricted,saving:true) }
    }

    @Test func boundedOfficeCopiesRejectWrongTypeTruncationAndMacros() throws {
        for profile in ["googledocs","googlesheets","googleslides"] {
            let office = try WorkspaceOffice(profile:profile)
            let xml = """
            <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
            <Override PartName="/\(office.mainPart)" ContentType="\(office.mime).main+xml"/>
            </Types>
            """
            func reply(_ bytes: Data) -> ServiceResponse {
                ServiceResponse(status:200,headers:["content-type":office.mime],body:bytes)
            }
            let files = [("[Content_Types].xml",Data(xml.utf8)),("_rels/.rels",Data("<Relationships/>".utf8)),
                         (office.mainPart,Data("<root/>".utf8))]
            let bytes = try OfficeArchive.store(files)
            try office.validate(reply(bytes))
            #expect(throws:ComponentAdapterError.invalid) { try office.validate(reply(Data(bytes.dropLast()))) }
            #expect(throws:ComponentAdapterError.invalid) { try office.validate(reply(Data("<html/>".utf8))) }
            #expect(throws:ComponentAdapterError.invalid) {
                try office.validate(reply(OfficeArchive.store(files + [("vbaProject.bin",Data([1]))])))
            }
            #expect(throws:ComponentAdapterError.invalid) {
                try office.verifyTypes(Data(xml.replacingOccurrences(of:office.mime,with:"application/pdf").utf8))
            }
            #expect(throws:ComponentAdapterError.invalid) { try office.verifyTypes(Data(("<!DOCTYPE Types>" + xml).utf8)) }
        }
    }

    @Test func onlyCreateOnTheBoundHostAndSelectedFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:url,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:url) }
        let pin = try ComponentFilePin.choose(url.resolvingSymlinksInPath(),directory:true)
        let host = UUID()
        func verify(entry: String = "googlesheets", id: String = "Sheet", target: UUID? = nil,
                    role: String = "output", actions: Set<String> = ["create"]) throws {
            let b = ComponentBinding(area:UUID(),component:UUID().uuidString,kind:.connector,entry:entry)
            let grant: ComponentFileGrant = ComponentFileGrant(pin:pin,actions:actions,resource:id,installation:b.component,
                area:b.area,entry:entry,binding:b.id,target:target ?? host)
            let settings = try CJ.object(["fileGrants":CJ.encoding([role:grant]),"resources":.array([.string("Sheet")]),
                                          "operations":.array([.string("list"),.string("export")])])
            try WorkspaceOffice.verifyOutput(settings,binding:b,target:host)
        }
        try verify()
        #expect(throws:ComponentAdapterError.denied) { try verify(id:"sheet") }
        #expect(throws:ComponentAdapterError.denied) { try verify(entry:"googlesheetsagent") }
        #expect(throws:ComponentAdapterError.denied) { try verify(target:UUID()) }
        #expect(throws:ComponentAdapterError.denied) { try verify(role:"source") }
        #expect(throws:ComponentAdapterError.denied) { try verify(actions:["create","read"]) }
    }
}
