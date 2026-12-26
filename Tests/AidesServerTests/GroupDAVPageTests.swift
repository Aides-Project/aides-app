import Foundation
import Testing
@testable import AidesServer

struct GroupDAVPageTests {
    let path = ["remote.php", "dav", "addressbooks", "users", "me", "work"]
    let base = "/cloud/remote.php/dav/addressbooks/users/me/work/"

    func parse(_ body: String, depth: Int = 1, preamble: String = "") throws -> DAVPage {
        let xml = preamble + """
        <multistatus xmlns="DAV:" xmlns:a="urn:ietf:params:xml:ns:carddav" xmlns:oc="http://owncloud.org/ns">
        \(body)
        </multistatus>
        """
        return try DAVPage.parse(response:.init(status:207, headers:[:], body:Data(xml.utf8)),
                                  endpoint:ServiceEndpoint(official:"https://origin.test:8443/cloud"),
                                  path:path, depth:depth)
    }

    @Test func mixedPropertiesAndNamespaces() throws {
        let page = try parse("""
        <response><href>\(base)</href><propstat><prop>
        <resourcetype><collection/><a:addressbook/></resourcetype>
        <current-user-privilege-set><privilege><read/></privilege><privilege><bind/></privilege>
        <privilege><write xmlns="urn:bogus"/></privilege></current-user-privilege-set>
        </prop><status>HTTP/1.1 200 OK</status></propstat></response>
        <response><href>\(base)%E5%9B%BE%20B.vcf</href><propstat><prop>
        <a:address-data><![CDATA[AB<&>]]></a:address-data><oc:fileid>9</oc:fileid>
        <getetag xmlns="other">wrong</getetag><getetag>&quot;rev&quot;</getetag>
        </prop><status>HTTP/1.1 200 OK</status></propstat>
        <propstat><prop><displayname/></prop><status>HTTP/1.1 403 Forbidden</status></propstat>
        </response><sync-token>urn:epoch:5</sync-token>
        """)
        try #require(page.rows.count == 2)
        #expect(page.token == "urn:epoch:5")
        let book = page.rows[0]
        #expect(book.canRead && book.canCreate)
        #expect(!book.canUpdate && !book.canDelete)
        #expect(book.properties["resourcetype"] == "addressbook")
        let person = page.rows[1]
        #expect(person.name == "图 B.vcf")
        #expect(person.etag == "\"rev\"")
        #expect(person.properties["fileid"] == "9")
        #expect(person.properties["address-data"] == "AB<&>")
        #expect(throws: ComponentAdapterError.denied) { try person.requireReadable() }
    }

    @Test func rejectsAmbiguity() throws {
        let entry = "<response><href>\(base)a</href><status>HTTP/1.1 404 Gone</status></response>"
        #expect(throws: (any Error).self) { try parse(entry, depth:0) }
        for xml in [entry + entry, "<response/>", "<sync-token>a</sync-token><sync-token>b</sync-token>",
                    "<response><href>\(base)a</href><propstat><prop><getetag/><getetag/></prop><status>HTTP/1.1 200</status></propstat></response>",
                    "<response><href>\(base)<x/>a</href><status>HTTP/1.1 200</status></response>",
                    "<response><href>\(base)a</href><status>HTTP/1.1 404</status><propstat/></response>",
                    String(repeating:"<a>",count:17) + String(repeating:"</a>",count:17)] {
            #expect(throws: (any Error).self) { try parse(xml) }
        }
        #expect(throws: (any Error).self) {
            try parse(entry, preamble:"<!DOCTYPE multistatus [<!ENTITY x SYSTEM 'https://other.test'>]>")
        }
    }

    @Test func rejectsOtherRootsAndEncodedTraversal() {
        for href in ["//other.test/root", "https://origin.test\(base)a", "/cloud/remote.php/dav/other/",
                     "\(base)foo/child", "\(base)../a", "\(base)%252f", "\(base)a%2Fb", "\(base)x?key=1"] {
            #expect(throws: (any Error).self) {
                try parse("<response><href>\(href)</href><status>HTTP/1.1 404 Gone</status></response>")
            }
        }
    }

    @Test func filePermissionsOnlyReplaceUnsupportedACL() throws {
        for (flags,status,allowed) in [("G",404,true),("RG",404,true),("R",404,false),("G",403,false)] {
            let body = """
            <multistatus xmlns="DAV:" xmlns:oc="http://owncloud.org/ns"><response>
            <href>/cloud/remote.php/dav/files/me/</href>
            <propstat><prop><oc:permissions>\(flags)</oc:permissions></prop><status>HTTP/1.1 200</status></propstat>
            <propstat><prop><current-user-privilege-set/></prop><status>HTTP/1.1 \(status)</status></propstat>
            </response></multistatus>
            """
            let page = try DAVPage.parse(response:.init(status:207,headers:[:],body:Data(body.utf8)),
                                         endpoint:ServiceEndpoint(official:"https://example.test/cloud"),
                                         path:DAVRead.root + ["files","me"], depth:0)
            #expect(page.rows.first?.canRead == allowed)
        }
    }
}
