import Foundation
import Testing
@testable import AidesServer

struct ServiceDAVTests {
    private func decode(_ body: String, prefix: String = "") throws -> [ServiceDAVItem] {
        let xml = prefix + "<multistatus xmlns=\"DAV:\">" + body + "</multistatus>"
        let response = ServiceResponse(status: 207, headers: [:], body: Data(xml.utf8))
        return try response.multistatus(on: ServiceEndpoint(official: "https://origin.test:8443/root"))
    }

    @Test func partialResults() throws {
        let rows = try decode("""
        <response><href>/root/a%20b%25</href>
          <propstat><prop><displayname>A &amp; B</displayname><resourcetype><collection/></resourcetype>
            <getcontenttype xmlns="urn:spoof">unexpected</getcontenttype></prop>
          <status>HTTP/1.1 200 OK</status></propstat>
          <propstat><prop><getetag/></prop><status>HTTP/1.1 403 Forbidden</status></propstat>
        </response>
        <response><href>https://origin.test:8443/root/%E5%9B%BE</href>
          <status>HTTP/1.1 412 Precondition Failed</status></response>
        """, prefix: "<?xml version=\"1.0\" encoding=\"utf-8\"?>")
        try #require(rows.count == 2)
        #expect(rows[0].url.path(percentEncoded: false) == "/root/a b%")
        #expect(rows[0].properties == ["displayname":"A & B", "resourcetype":"collection"])
        #expect(rows[0].failures == ["getetag":403])
        #expect(rows[1].status == 412 && rows[1].url.path(percentEncoded: false) == "/root/图")
    }

    @Test func invalidStatusOrDestination() throws {
        for href in ["/root/../secret", "/root/%2e%2e/secret", "/root/%252e%252e/secret",
                     "/root/a%2fb", "//elsewhere.test/root", "https://origin.test/root/good",
                     "https://other.test:8443/root/a", "/rooted/x", "/root/a?q=1"] {
            #expect(throws: ComponentAdapterError.invalid) {
                try decode("<response><href>\(href)</href><status>HTTP/1.1 200 OK</status></response>")
            }
        }
        for body in ["<response/>", "<response><href>/root</href></response>",
                     "<response><href>/root</href><status>200</status></response>",
                     "<response><href>/root</href><href>/root</href><status>HTTP/1.1 200</status></response>",
                     "<response><href>/root</href><propstat><prop/></propstat></response>"] {
            #expect(throws: ComponentAdapterError.invalid) { try decode(body) }
        }
        #expect(throws: ComponentAdapterError.invalid) {
            try decode("", prefix: "<!DOCTYPE multistatus [<!ENTITY x SYSTEM 'https://other.test'>]>")
        }
    }

    @Test func rangesAndOutcomes() throws {
        let response = ServiceResponse(status: 206, headers: ["content-range":"bytes 2-3/5"], body: Data([1,2]))
        #expect(try response.chunk(range: 2..<4, total: 5) == response.body)
        #expect(throws: ComponentAdapterError.invalid) { try response.chunk(range: 1..<3, total: 5) }
        #expect(throws: ComponentAdapterError.invalid) { try response.chunk(range: 2..<4, total: 7) }
        for (status, error) in [(207, ComponentAdapterError.invalid), (409, .conflict), (412, .conflict),
                                (403, .denied), (429, .unavailable)] {
            #expect(throws: error) {
                try ServiceResponse(status: status, headers: [:], body: Data()).requireSuccess()
            }
        }
    }
}
