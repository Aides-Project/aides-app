#if DEBUG
import Foundation
import Testing
@testable import AidesServer

struct GroupH02siteTLSTests {
    /// Reuse the test-only CA generator and ephemeral TLS listener. No global
    /// trust settings, external DNS, credentials or shared test files.
    private let peer = """
    import sys
    sys.path.insert(0, sys.argv[1])
    import standard_oauth as fixture
    class Site(fixture.Handler):
        def do_GET(self):
            fixture.trace(self.path)
            if self.headers.get("Host") != "api.example.com:8443":
                return self.reply(403, {})
            if self.path in ("/.well-known/caldav", "/.well-known/carddav"):
                if "Authorization" in self.headers or "Cookie" in self.headers:
                    return self.reply(403, {})
                self.send_response(301)
                self.send_header("Location", "/cloud/remote.php/dav/" if self.path.endswith("caldav")
                                 else "https://auth.example.com:8443/cloud/remote.php/dav/")
            elif self.path == "/cloud/remote.php/dav/":
                if self.headers.get("Authorization") != "Bearer fixture":
                    return self.reply(403, {})
                self.send_response(307)
                self.send_header("Location", "/cloud/other")
            elif self.path == "/cloud/api/v1/bookmarks":
                self.send_response(200)
                self.send_header("Link", '<?max_id=23>; rel="next"')
                self.send_header("Link", '<?min_id=88>; rel="prev"')
            else:
                return self.reply(404, {})
            self.send_header("Content-Length", "0")
            self.end_headers()
    fixture.Handler = Site
    fixture.serve()
    """

    @Test func discoveryAndPaginationOnPinnedTransport() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixtures = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/Transport")
        let server = Process(), output = Pipe()
        server.executableURL = URL(filePath: "/usr/bin/python3")
        server.arguments = ["-I", "-B", "-c", peer, fixtures.path]
        server.currentDirectoryURL = root
        server.standardOutput = output
        try server.run()
        defer { stopLoopbackServer(server) }
        let line = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in: .whitespacesAndNewlines)))
        let ca = try Data(contentsOf: root.appending(path: "ca.der"))
        let transport = ServiceTransport(loopbackTestAnchor: ca, port: port)
        let site = try ServiceInstance(bound: "https://api.example.com:8443/cloud", privateNetwork: false)
        let wrong = try ServiceInstance(bound: "https://wrong.example:8443/cloud", privateNetwork: false)
        await #expect(throws: ServiceTransportError.connection) {
            try await wrong.discoverDAV(.caldav, transport: transport) {}
        }
        let dav = try await site.discoverDAV(.caldav, transport: transport) {}
        #expect(dav.absoluteString == "https://api.example.com:8443/cloud/remote.php/dav/")
        await #expect(throws: ServiceTransportError.redirect) {
            try await site.discoverDAV(.carddav, transport: transport) {}
        }
        await #expect(throws: ServiceTransportError.redirect) {
            try await transport.send(site.endpoint, url: dav, method: "GET",
                                     headers: ["Authorization": "Bearer fixture"])
        }
        let url = try site.endpoint.url(segments: ["api", "v1", "bookmarks"])
        let page = try await transport.send(site.endpoint, url: url, method: "GET")
        var pages = ServicePagination(initial: url)
        let next = try site.nextLink(page.headers["link"], from: url, pages: &pages) {
            $0 == [URLQueryItem(name: "max_id", value: "23")]
        }
        #expect(next?.absoluteString == url.absoluteString + "?max_id=23")
        #expect(page.headers["link"]?.contains("prev") == true)
        let calls = try String(contentsOf: root.appending(path: "calls"), encoding: .utf8)
        #expect(calls.split(separator: "\n") == [
            "/.well-known/caldav", "/.well-known/carddav", "/cloud/remote.php/dav/", "/cloud/api/v1/bookmarks"
        ])
    }
}
#endif
