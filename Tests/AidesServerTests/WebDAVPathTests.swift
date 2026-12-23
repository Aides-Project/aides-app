import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct WebDAVPathTests {
    let root = "https://origin.test:8443/remote.php/dav/files/test/Space%20Folder/"
    let base = "/remote.php/dav/files/test/Space%20Folder/"

    @Test func pathValidation() throws {
        let endpoint = try ServiceEndpoint(official:root)
        let path = try WebDAVPath("图/100% .txt")
        #expect(try endpoint.url(segments:path.parts).absoluteString == root + "%E5%9B%BE/100%25%20.txt")
        #expect(throws: ComponentAdapterError.invalid) { try WebDAVPath("") }
        #expect(try WebDAVPath("",root:true).parts.isEmpty)
        for invalid in ["/root","./a","a/../b","a/","a//b","https://other.test","%2f","%252e","a\\b",
                        "a/../","a#b","a?b","\u{202e}rs","\u{0}x",String(repeating:"图",count:86)] {
            #expect(throws: ComponentAdapterError.invalid) { try WebDAVPath(invalid) }
        }
        #expect(try WebDAVPath("é") != WebDAVPath("e\u{301}"))
        #expect(WebDAVEntry.strong("\"x-1\""))
        for weak in ["*", "\"etag one\"", "\"first\",\"second\"", "W/\"1\"", "\"\r\n\""] {
            #expect(!WebDAVEntry.strong(weak))
        }
    }

    @Test func multistatusIsScopedToRequestNotOnlyEndpoint() throws {
        let endpoint = try ServiceEndpoint(official:root)
        let path = try WebDAVPath("reports")
        func checked(_ child: String, depth:Int = 1) throws -> [WebDAVEntry] {
            let text = """
            <multistatus xmlns="DAV:"><response><href>\(base)reports/</href>
            <propstat><prop><resourcetype><collection/></resourcetype></prop><status>HTTP/1.1 200 OK</status></propstat>
            </response><response><href>\(base)\(child)</href>
            <propstat><prop><resourcetype/><getlastmodified>Sun, 06 Nov 1994 08:49:37 GMT</getlastmodified>
            <getcontentlength>1023</getcontentlength></prop><status>HTTP/1.1 200 OK</status></propstat>
            <propstat><prop><getetag/></prop><status>HTTP/1.1 403 Forbidden</status></propstat>
            </response></multistatus>
            """
            let response = ServiceResponse(status:207,headers:[:],body:Data(text.utf8))
            return try path.checked(response.multistatus(on:endpoint),on:endpoint,depth:depth).children
        }
        let item = try #require(checked("reports/%E5%9B%BE%25").first)
        #expect(item.kind == "file" && item.path.name == "图%" && item.partial)
        #expect(item.size == 1023 && item.modified == "1994-11-06T08:49:37Z")
        #expect(item.code == 403 && item.detail == "getetag 403" && item.etag.isEmpty)
        for other in ["elsewhere/secret","reports","reports/a/b","reports%2fx","reports/%00"] {
            #expect(throws: ComponentAdapterError.invalid) { try checked(other) }
        }
        #expect(throws: ComponentAdapterError.invalid) { try checked("reports/child",depth:0) }
    }

    @Test func neverTreatUnknownDAVTypesAsRegularFiles() throws {
        let endpoint = try ServiceEndpoint(official:root)
        let path = try WebDAVPath("test")
        for marker in ["<redirectref/>","<collection/><redirectref/>","<collection xmlns='urn:spoof'/>",
                       "<collection><link/></collection>","<collection/><collection/>","unsupported"] {
            let xml = """
            <multistatus xmlns="DAV:"><response><href>\(base)test</href>
            <propstat><prop><resourcetype>\(marker)</resourcetype><getetag>"v"</getetag></prop>
            <status>HTTP/1.1 200 OK</status></propstat></response></multistatus>
            """
            let response = ServiceResponse(status:207,headers:[:],body:Data(xml.utf8))
            let row = try path.checked(response.multistatus(on:endpoint),on:endpoint,depth:0).selfItem
            #expect(!row.usable && row.partial && row.code != 200)
        }
    }

    @Test func missingSizeAndWeakTagsCannotOfferTransfers() throws {
        func actions(_ size:Int, _ type:String, _ tag:String, name:String = "doc.txt") throws -> Set<FileLocationAction> {
            let row = CJ.object(["name":.string(name),"path":.string(name),"kind":.string(type),
                                 "code":.int(200),"size":.int(size),"etag":.string(tag)])
            return try ResolvedLocationItem(row:row,provider:.webdav,folder:"",
                                            allowed:[.read,.preview,.create,.details,.browse]).actions
        }
        let version = "\"v1\""
        #expect(try actions(-1,"file",version) == [.details])
        #expect(try actions(0,"file",version) == [.details,.read,.preview])
        #expect(try !actions(FileCopyPlan.maximumBytes + 1,"file",version).contains(.read))
        #expect(try actions(1,"file","W/" + version) == [.details])
        #expect(try actions(0,"folder","") == [.details,.browse])
        #expect(try actions(128 << 10,"file",version).contains(.preview))
        #expect(try actions((128 << 10) + 1,"file",version) == [.details,.read])
        #expect(try actions(1,"file",version,name:"export.bin") == [.details,.read])
        #expect(try actions(1,"file",version,name:"auth.json") == [.details])
        #expect(try actions(FormatRegistration.maxBytes,"file",version,name:"report.PDF") == [.details,.preview])
        #expect(try actions(FormatRegistration.maxBytes + 1,"file",version,name:"report.PDF") == [.details])
    }

    @Test func approvedRoutesAreClosed() throws {
        let routes = WebDAVService.routes
        #expect(ServiceHost.adapters.contains { $0 == WebDAVService.self })
        #expect(Set(routes.map(\.operation)).count == routes.count)
        for route in routes {
            #expect(route.requiresResource && route.scopes.contains("dav.list"))
            #expect(route.methods == ["appPassword"] && route.origin == "https://webdav.invalid")
            #expect(route.inputs.isDisjoint(with:["url","endpoint","host","headers","method","depth"]))
            #expect(!route.callers.contains("automation") || route.action == "refresh")
        }
    }
}
