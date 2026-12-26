import Foundation
import Testing
@testable import AidesServer

struct GroupDAVReadTests {
    private func plan(_ read: DAVRead, profile: String = "carddav", action: String = "read") throws -> ServicePlan {
        let endpoint = try ServiceEndpoint(official:"https://example.test/cloud")
        let scope = try DAVScope(profile:profile,uid:"me")
        return try read.plan(on:endpoint,path:scope.home + ["work"],action:action,headers:[:],profile:profile)
    }

    @Test func readTemplates() throws {
        let find = try plan(.find(depth:1), profile:"nextcloud")
        #expect(find.method == "PROPFIND" && !find.mutating)
        #expect(String(decoding:find.body!, as:UTF8.self).contains("<oc:fileid/>"))
        let cards = try plan(.contacts(text:"A&B <x/>"))
        #expect(cards.headers["depth"] == "1" && cards.method == "REPORT")
        #expect(String(decoding:cards.body!, as:UTF8.self).contains("A&amp;B &lt;x/&gt;"))
        let multiple = try plan(.multiget(names:["a b.vcf"]))
        #expect(multiple.headers["depth"] == "0")
        #expect(String(decoding:multiple.body!, as:UTF8.self).contains("/cloud/remote.php/dav/addressbooks/users/me/work/a%20b.vcf"))
        let dates = DAVRead.calendar(start:"20260308T030000Z", end:"20260309T060000Z")
        #expect(try plan(dates,profile:"caldav").method == "REPORT")
        #expect(throws: (any Error).self) { try plan(dates) }
        #expect(throws: (any Error).self) { try plan(.calendar(start:"20260230T030000Z", end:"20260309T060000Z"),profile:"caldav") }
        #expect(throws: (any Error).self) { try plan(.multiget(names:["../other.vcf"])) }
        #expect(throws: (any Error).self) { try plan(.multiget(names:["a.vcf","a.vcf"])) }
        #expect(throws: (any Error).self) { try plan(.contacts(text:"A"),profile:"nextcloud") }
        #expect(throws: (any Error).self) { try plan(.find(depth:2)) }
    }

    @Test func mutationsRequireStrongRevisionAndCorrectUser() throws {
        let scope = try DAVScope(profile:"caldav",uid:"me")
        let path = scope.home + ["work","event.ics"]
        #expect(try scope.conditions(path,action:"create",etag:nil) == ["if-none-match":"*"])
        #expect(try scope.conditions(path,action:"delete",etag:"\"7\"") == ["if-match":"\"7\""])
        for tag in ["*", "W/\"7\"", "7", "\"7\"\r\nx: 8", "\"7\",\"9\""] {
            #expect(throws: ComponentAdapterError.conflict) { try scope.conditions(path,action:"update",etag:tag) }
        }
        let contacts = try DAVScope(profile:"carddav",uid:"me")
        #expect(throws: ComponentAdapterError.denied) {
            try contacts.conditions(contacts.home + ["z-server-generated--system","p.vcf"],action:"create",etag:nil)
        }
        #expect(throws: ComponentAdapterError.denied) { try scope.conditions(contacts.home,action:"create",etag:nil) }
        let files = try DAVScope(profile:"nextcloud", uid:"me")
        try files.check(DAVRead.root + ["versions","me","versions","42"],versions:true)
        #expect(throws: ComponentAdapterError.denied) { try files.check(DAVRead.root + ["versions","me","restore","42"],versions:true) }
        #expect(throws: ComponentAdapterError.denied) { try files.check(DAVRead.root + ["files","other","x"]) }
    }

    @Test func pinDiscoveredPrincipalAndHome() async throws {
        let site = try ServiceInstance(endpoint:ServiceEndpoint(official:"https://origin.test/cloud"))
        for uid in ["me","other"] {
            do {
                let rows = try await DAVClient.discover(in:site,profile:"caldav",uid:"me") { path,depth in
                    let root = "/cloud/remote.php/dav/"
                    let current = try site.endpoint.url(segments:path,trailingSlash:true).path(percentEncoded:true)
                    func entry(_ href: String, _ property: String) -> String {
                        "<response><href>\(href)</href><propstat><prop>\(property)</prop><status>HTTP/1.1 200</status></propstat></response>"
                    }
                    let body: String
                    if path == DAVRead.root {
                        body = entry(current,"<current-user-principal><href>\(root)principals/users/\(uid)/</href></current-user-principal>")
                    } else if path[2] == "principals" {
                        body = entry(current,"<c:calendar-home-set><href>\(root)calendars/me/</href></c:calendar-home-set>")
                    } else {
                        #expect(depth == 1)
                        let type = "<resourcetype><collection/><c:calendar/></resourcetype>"
                        let read = "<current-user-privilege-set><privilege><read/></privilege></current-user-privilege-set>"
                        body = entry(current,"<displayname>Home</displayname>") + entry(current + "work/",type + read)
                            + entry(current + "other/",type)
                    }
                    let xml = "<multistatus xmlns=\"DAV:\" xmlns:c=\"urn:ietf:params:xml:ns:caldav\">\(body)</multistatus>"
                    return ServiceResponse(status:207,headers:[:],body:Data(xml.utf8))
                }
                #expect(uid == "me")
                #expect(rows.map(\.name) == ["work"])
            } catch ComponentAdapterError.denied {
                #expect(uid == "other")
            }
        }
    }
}
