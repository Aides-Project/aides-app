#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GoogleDriveTransferTests {
    @Test func failClosedRoutes() throws {
        let routes = GoogleDriveService.routes
        #expect(Set(routes.map(\.operation)) == ["browse","details","preview","download","export","upload"])
        for route in routes {
            #expect(route.callers == ["view"] && route.methods == ["oauth"] && route.requiresResource)
            #expect(route.origin == "https://www.googleapis.com" && route.scopes.contains("drive.list"))
            #expect(route.profile == "googledrive" && !route.inputs.contains("url"))
            #expect((route.action == "create") == ["download","export","upload"].contains(route.operation))
        }
        let view = try HostAccount.decode(.object(["id":.id(UUID()),"generation":.id(UUID()),
            "workspace":.id(UUID()),"owner":.id(UUID()),"installation":.id(UUID()),
            "entry":.string("googledrive"),"declaration":.string("googledrive"),"origin":.string(GoogleDriveOAuth.origin),
            "name":.string("Test"),"subject":.string("42"),"method":.string("oauth"),
            "privateNetwork":.bool(false),"permissions":.array([.string("drive.list")])]))
        #expect(throws:ComponentAdapterError.unavailable) { try GoogleDriveService.requireView(view) }
        try GoogleDriveOAuth.$reviewed.withValue(GoogleDriveOAuthTests.human) {
            try GoogleDriveService.requireView(view)
            for (field,value) in ["method":CJ.string("token"),"entry":.string("googledriveagent"),
                                   "origin":.string("https://drivemcp.googleapis.com"),
                                   "permissions":.array([.string("drive.list"),.string("drive.agent")])] {
                var row = try #require(CJ.encoding(view).objectValue)
                row[field] = value
                #expect(throws:ComponentAdapterError.denied) { try GoogleDriveService.requireView(HostAccount.decode(.object(row))) }
            }
        }
    }

    @Test func explicitNativeExportOnly() async throws {
        let catalog = GoogleDriveCatalog(scope:"view") { path, query, limit in
            #expect(path == ["drive","v3","files","Doc","export"])
            #expect(query == [.init(name:"mimeType",value:"application/pdf")])
            #expect(limit == 10_000_000)
            return ServiceResponse(status:200,headers:["content-type":"application/pdf"],body:Data("%PDF-content".utf8))
        }
        let row = try GoogleDriveItem(GoogleDriveCatalogTests.file("Doc",mime:"application/vnd.google-apps.document"),scope:"view")
        #expect(try await catalog.bytes(row,format:"pdf") == Data("%PDF-content".utf8))
        for format in [nil,"docx","xlsx","text/plain"] {
            await #expect(throws:ComponentAdapterError.denied) { try await catalog.bytes(row,format:format) }
        }
        let invalid = GoogleDriveCatalog(scope:"view") { _,_,_ in
            ServiceResponse(status:200,headers:["content-type":"application/pdf"],body:Data("blocked".utf8))
        }
        await #expect(throws:ComponentAdapterError.invalid) { try await invalid.bytes(row,format:"pdf") }
    }

    @Test func projectionAndPreviewRespectActualLimitsBeforeTransfer() async throws {
        let catalog = GoogleDriveCatalog(scope:"view") { _, _, _ in
            Issue.record("Ineligible preview downloaded content")
            throw ComponentAdapterError.failed
        }
        for (name, size, page, actions) in [
            ("Note.txt", 5, 2, Set<FileLocationAction>([.details,.preview,.read])),
            ("Archive.zip", 5, 1, [.details,.read]),
            ("Oversize.csv", FilePreviewSupport.textLimit + 1, 1, [.details,.read]),
            ("Oversize.pdf", FilePreviewSupport.renderedLimit + 1, 1, [.details]),
            ("Large.pdf", FileCopyPlan.maximumBytes + 1, 501, [.details,.preview]),
            ("Shortcut.GDOC", 5, 1, [.details])
        ] {
            var fields = try #require(GoogleDriveCatalogTests.file("A").objectValue)
            fields["name"] = .string(name)
            fields["size"] = .string(String(size))
            let item = try GoogleDriveItem(.object(fields),scope:"view")
            let ticket = try ResolvedLocationItem(row:item.row(folder:""),provider:.googledrive,folder:"",
                                                  allowed:[.preview,.read,.details,.create])
            #expect(ticket.actions == actions)
            await #expect(throws:(any Error).self) { try await catalog.previewBytes(item,page:page) }
        }
    }

    @Test func createOnlyAndReadback() async throws {
        let bytes = Data("hello".utf8)
        let plan = try GoogleDriveUpload.multipart(parent:"Folder",name:"File.txt",data:bytes)
        #expect(plan.method == "POST" && plan.mutating)
        let multipart = String(decoding:try #require(plan.body),as:UTF8.self)
        #expect(multipart.contains(#""parents":["Folder"]"#) && multipart.contains("\r\n\r\nhello\r\n"))
        let item = GoogleDriveCatalogTests.file("New",parent:"Folder")
        let parent = GoogleDriveCatalogTests.file("Folder",mime:GoogleDriveItem.folder)
        let catalog = GoogleDriveCatalog(scope:"view") { path, query, _ in
            if path.last == "Folder" { return try GoogleDriveCatalogTests.response(parent) }
            if path.last == "New" {
                if query.contains(.init(name:"alt",value:"media")) { return ServiceResponse(status:200,headers:[:],body:bytes) }
                return try GoogleDriveCatalogTests.response(item)
            }
            return try GoogleDriveCatalogTests.response(.object(["files":.array([item])]))
        }
        let current = try await catalog.metadata("Folder")
        await #expect(throws:ComponentAdapterError.conflict) {
            try await catalog.vacant(root:"Folder",folder:"",name:"FILE.TXT",version:current.version)
        }
        await #expect(throws:ComponentAdapterError.denied) {
            try await catalog.vacant(root:"Folder",folder:"",name:"cloud.GDOC",version:current.version)
        }
        let reply = try GoogleDriveCatalogTests.response(item)
        #expect(try await catalog.verify(reply,root:"Folder",folder:"",parent:current,name:"File.txt",content:bytes).id == "New")
        await #expect(throws:ComponentAdapterError.unknown) {
            try await catalog.verify(reply,root:"Folder",folder:"",parent:current,name:"File.txt",content:Data("wrong".utf8))
        }
    }
}
#endif
