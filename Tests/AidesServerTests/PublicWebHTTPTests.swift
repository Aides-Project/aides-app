#if DEBUG
import Foundation
import NIOCore
import NIOHTTP1
import Testing
@testable import AidesServer

struct PublicWebHTTPTests {
    @Test func onlyAnonymousPublicOrigins() throws {
        for raw in ["https://127.0.0.1", "https://[::1]", "https://[::ffff:127.0.0.1]",
                    "https://10.0.0.1", "https://169.254.169.254", "https://[fd00::1]", "https://localhost",
                    "https://host.local", "https://box.home.arpa", "https://drivemcp.googleapis.com",
                    "http://site.test:443", "https://site.test:80", "https://site.test:8443",
                    "https://user:pass@site.test", "ftp://site.test", "https://site.test/path#secret",
                    "http://site.test", "http://site.test:80", "https://site%2Etest"] {
            let url = try #require(URL(string: raw))
            #expect(throws: ServiceTransportError.self) { try PublicWebHTTP.Hop(url) }
        }
        let url = try #require(URL(string: "https://site.test:443?q=x%2By+z"))
        let hop = try PublicWebHTTP.Hop(url)
        #expect(hop.endpoint.port == 443 && !hop.endpoint.privateNetwork)
        #expect(hop.request.headers.first(name: "host") == "site.test:443")
        #expect(hop.request.uri == "/?q=x%2By+z")
        let publicIP = try SocketAddress(ipAddress: "93.184.216.34", port: 443)
        let privateIP = try SocketAddress(ipAddress: "192.168.24.22", port: 443)
        #expect(try hop.endpoint.select([publicIP]) == publicIP)
        for answers in [[publicIP, privateIP], [privateIP, publicIP], []] {
            #expect(throws: ServiceTransportError.address) { try hop.endpoint.select(answers) }
        }
        let v6 = try PublicWebURL.page("https://[2606:4700:4700::1111]/资料")
        let ipv6 = try PublicWebHTTP.Hop(v6)
        #expect(ipv6.endpoint.host == "2606:4700:4700::1111")
        #expect(ipv6.request.headers.first(name: "host") == "[2606:4700:4700::1111]")
        #expect(ipv6.request.uri == "/%E8%B5%84%E6%96%99")
        let search = try PublicWebHTTP.Hop(MwmblSearch.url("summer flowers"))
        #expect(search.request.headers.first(name: "accept") == "application/json")
    }

    @Test func preflightCannotStartLateOrOverBudget() async throws {
        let url = try #require(URL(string: "https://site.test"))
        await #expect(throws: ServiceTransportError.timeout) {
            try await PublicWebHTTP.get(url, limit: 32, deadline: .now) { Issue.record("late write") }
        }
        for limit in [-1, ServiceTransport.maximum + 1] {
            await #expect(throws: ServiceTransportError.limit) {
                try await PublicWebHTTP.get(url, limit: limit, deadline: .now + .seconds(5)) { Issue.record("wrote") }
            }
        }
    }

    @Test func anonymousSingleHopNeverFollowsOrRetries() async throws {
        try await fixture { peer in
            let ok = try await peer.hop("/a%2Fb?q=x%2By+z").get(limit: 2, deadline: .now + .seconds(5)) {}
            #expect(ok.status == 200 && ok.body == Data("ok".utf8))
            #expect(ok.headers["content-type"] == "text/plain")
            #expect(ok.headers["set-cookie"] == nil)
            let moved = try await peer.hop("/redirect").get(limit: 0, deadline: .now + .seconds(5)) {}
            #expect(moved.status == 302 && moved.body.isEmpty)
            #expect(moved.headers["location"] == "http://127.0.0.1/never")
            let busy = try await peer.hop("/busy").get(limit: 0, deadline: .now + .seconds(5)) {}
            #expect(busy.status == 429 && busy.headers.isEmpty && busy.body.isEmpty)
            let paths = ["/a%2Fb?q=x%2By+z", "/redirect", "/busy"]
            #expect(peer.calls == paths)
        }
    }

    @Test func challengeHeaderBlocksBeforeReadingOrFollowingEvenOnSuccess() async throws {
        try await fixture { peer in
            for path in ["/challenge", "/challenged-redirect"] {
                await #expect(throws: WebAccessError.blocked) {
                    try await peer.hop(path).get(limit: 0, deadline: .now + .seconds(5)) {}
                }
            }
            let ok = try await peer.hop("/guide").get(limit: 2, deadline: .now + .seconds(5)) {}
            #expect(ok.body == Data("ok".utf8))
            #expect(ok.headers["cf-mitigated"] == nil)
            #expect(peer.calls == ["/challenge", "/challenged-redirect", "/guide"])
        }
    }

    @Test func malformedAmbiguousAndOversizedResponsesDoNotYieldPartialData() async throws {
        try await fixture { peer in
            for path in ["/two-locations", "/two-types", "/gzip", "/two-encodings"] {
                await #expect(throws: ServiceTransportError.response) {
                    try await peer.hop(path).get(limit: 10, deadline: .now + .seconds(5)) {}
                }
            }
            for path in ["/many", "/large-header", "/truncated", "/ambiguous-length", "/trailer"] {
                await #expect(throws: ServiceTransportError.self) {
                    try await peer.hop(path).get(limit: 10, deadline: .now + .seconds(5)) {}
                }
            }
            for path in ["/chunked", "/plain"] {
                let ok = try await peer.hop(path).get(limit: 2, deadline: .now + .seconds(5)) {}
                #expect(ok.body == Data("ok".utf8))
                await #expect(throws: ServiceTransportError.limit) {
                    try await peer.hop(path).get(limit: 1, deadline: .now + .seconds(5)) {}
                }
            }
        }
    }

    @Test func verifyPeerAndLeaseBeforeWriting() async throws {
        enum Denial: Error { case withdrawn }
        try await fixture { peer in
            await #expect(throws: ServiceTransportError.connection) {
                try await peer.hop("/bad-name", host: "wrong.test").get(limit: 10, deadline: .now + .seconds(5)) {
                    Issue.record("unverified TLS peer")
                }
            }
            await #expect(throws: Denial.withdrawn) {
                try await peer.hop("/revoked").get(limit: 10, deadline: .now + .seconds(5)) {
                    throw Denial.withdrawn
                }
            }
            await #expect(throws: ServiceTransportError.timeout) {
                try await peer.hop("/expired").get(limit: 10, deadline: .now + .milliseconds(200)) {
                    // Simulate a late success from a non-cooperative approval check.
                    try? await Task.sleep(for: .seconds(3))
                }
            }
            _ = try await peer.hop("/after").get(limit: 2, deadline: .now + .seconds(5)) {}
            #expect(peer.calls == ["/after"])
        }
    }

    @Test func cancellationAndMonotonicDeadlineDuringResponse() async throws {
        try await fixture { peer in
            let task = Task {
                try await peer.hop("/stall").get(limit: 16, deadline: .now + .seconds(10)) {}
            }
            defer { task.cancel() }
            let until = ContinuousClock.now + .seconds(3)
            while peer.calls.isEmpty && .now < until { try await Task.sleep(for: .milliseconds(10)) }
            try #require(peer.calls == ["/stall"])
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
            await #expect(throws: ServiceTransportError.timeout) {
                try await peer.hop("/stall").get(limit: 16, deadline: .now + .milliseconds(750)) {}
            }
            #expect(peer.calls == ["/stall", "/stall"])
        }
    }

    private struct Peer: Sendable {
        let root: URL
        let https: Int
        let ca: Data

        func hop(_ path: String, host: String = "api.example.com") throws -> PublicWebHTTP.Hop {
            let url = try #require(URL(string: "https://\(host)\(path)"))
            var hop = try PublicWebHTTP.Hop(url)
            try hop.routeToFixture(port: https, anchor: ca)
            return hop
        }

        var calls: [String] {
            let text = try? String(contentsOf: root.appending(path: "calls"), encoding: .utf8)
            return (text ?? "").split(separator: "\n").map(String.init)
        }
    }

    private func fixture(_ perform: (Peer) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixtures = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/Transport")
        let server = Process(), output = Pipe()
        server.executableURL = URL(filePath: "/usr/bin/python3")
        server.arguments = ["-I", "-B", "-c", Self.stub, fixtures.path]
        server.currentDirectoryURL = root
        server.standardOutput = output
        try server.run()
        defer { stopLoopbackServer(server) }
        let line = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in: .whitespacesAndNewlines)))
        let ca = try Data(contentsOf: root.appending(path: "ca.der"))
        try await perform(Peer(root: root, https: port, ca: ca))
    }

    // Existing temporary CA and ephemeral TLS loopback only. No external DNS.
    private static let stub = #"""
    import socketserver, sys, time
    sys.path.insert(0, sys.argv[1])
    import standard_oauth as fixture
    class Site(fixture.Handler):
        protocol_version = "HTTP/1.1"
        def do_GET(self):
            fixture.trace(self.path)
            assert self.headers["Host"] == "api.example.com"
            assert self.headers["Accept-Encoding"] == "identity"
            assert self.headers["Connection"] == "close"
            assert {k.lower() for k in self.headers} == {"host", "accept", "user-agent", "accept-encoding", "connection"}
            p = self.path
            if p == "/stall":
                time.sleep(5)
                return
            self.send_response(302 if p in ("/redirect", "/two-locations", "/challenged-redirect") else 429 if p == "/busy" else 200)
            self.send_header("Content-Type", "text/plain")
            self.send_header("Set-Cookie", "synthetic=1")
            if p in ("/challenge", "/challenged-redirect"): self.send_header("CF-Mitigated", "challenge")
            if p == "/challenged-redirect": self.send_header("Location", "/never")
            if p == "/guide": self.send_header("cf-mitigated", "challenge-information")
            if p == "/busy": self.send_header("Retry-After", "5")
            if p in ("/redirect", "/two-locations"): self.send_header("Location", "http://127.0.0.1/never")
            if p == "/two-locations": self.send_header("location", "/other")
            if p == "/two-types": self.send_header("CONTENT-Type", "text/html")
            if p in ("/gzip", "/busy"): self.send_header("Content-Encoding", "gzip")
            if p == "/two-encodings":
                self.send_header("Content-Encoding", "identity")
                self.send_header("content-encoding", "gzip")
            if p == "/many":
                for i in range(150): self.send_header("X-" + str(i), "1")
            if p == "/large-header": self.send_header("X-Unused", "a"*70000)
            if p == "/ambiguous-length": self.send_header("Content-Length", "1")
            if p in ("/chunked", "/trailer"):
                self.send_header("Transfer-Encoding", "chunked")
                self.end_headers()
                self.wfile.write(b"1\r\no\r\n1\r\nk\r\n0\r\n" + (b"Content-Type: x\r\n" if p == "/trailer" else b"") + b"\r\n")
                return
            self.send_header("Content-Length", "5" if p == "/truncated" else "2")
            self.end_headers()
            self.wfile.write(b"ok")
    fixture.Handler = Site
    class Server(socketserver.ThreadingMixIn, fixture.Server):
        daemon_threads = True
    fixture.Server = Server
    fixture.serve()
    """#
}
#endif
