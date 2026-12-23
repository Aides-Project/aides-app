#if DEBUG
import Foundation
import NIOHTTP1
import Testing
@testable import AidesServer

struct ServiceTransportTests {
    private func fixture(_ mode: String = "http", _ body: (ServiceTransport) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = Process(), pipe = Pipe()
        let script = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/Transport/loopback.py")
        server.executableURL = URL(filePath: "/usr/bin/python3")
        server.arguments = ["-I", script.path, mode]
        server.currentDirectoryURL = root
        server.standardOutput = pipe
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { stopLoopbackServer(server) }
        let line = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in: .whitespacesAndNewlines)))
        let anchor = try Data(contentsOf: root.appending(path: mode == "untrusted" ? "other.der" : "ca.der"))
        try await body(ServiceTransport(loopbackTestAnchor: anchor, port: port))
    }

    @Test func implicitTLS() async throws {
        try await fixture("imaps") { transport in
            let endpoint = try ServiceEndpoint(official: "imaps://origin.test:993")
            try await transport.mail(endpoint) { stream in
                #expect(try await stream.readLine() == Data("* OK ready".utf8))
                try await stream.write(Data("A1 NOOP\r\n".utf8))
                #expect(try await stream.readLine() == Data("A1 OK".utf8))
                #expect(try await stream.read(count: 4) == Data([0, 1, 2, 3]))
                #expect(try await stream.readLine().isEmpty)
            }
        }
    }

    @Test(arguments: ["starttls", "smtps"]) func secureSubmission(mode: String) async throws {
        try await fixture(mode) { transport in
            let endpoint = try ServiceEndpoint(official: mode == "smtps" ? "smtps://origin.test:465" : "smtp+starttls://origin.test:587")
            try await transport.mail(endpoint) { stream in
                if mode == "smtps" { #expect(try await stream.readLine() == Data("220 secure".utf8)) }
                try await stream.write(Data("EHLO [127.0.0.1]\r\n".utf8))
                #expect(try await stream.readLine() == Data("250 OK".utf8))
            }
        }
    }

    @Test(arguments: ["downgrade", "refuse", "injection"]) func noPlaintextFallback(mode: String) async throws {
        try await fixture(mode) { transport in
            let endpoint = try ServiceEndpoint(official: "smtp+starttls://origin.test:587")
            await #expect(throws: ServiceTransportError.connection) {
                try await transport.mail(endpoint) { _ in Issue.record("insecure stream exposed") }
            }
        }
    }

    @Test func tlsAndHeaders() async throws {
        try await fixture { transport in
            let api = try ServiceEndpoint(official: "https://origin.test")
            let wrong = try ServiceEndpoint(official: "https://wrong.test")
            let url = try api.url()
            await #expect(throws: ServiceTransportError.connection) {
                try await transport.send(wrong, url: wrong.url(), method: "GET")
            }
            for header in [["Host": "other.test"], ["Authorization": "secret\r\nX: wrong"],
                           ["Connection": "upgrade"], ["Content-Length": "200"], ["Cookie": "foo"]] {
                await #expect(throws: ServiceTransportError.request) {
                    try await transport.send(api, url: url, method: "GET", headers: header)
                }
            }
            await #expect(throws: ServiceTransportError.endpoint) {
                try await transport.send(api, url: url, method: "MOVE", headers: ["Destination": "https://wrong.test"])
            }
            let response = try await transport.send(api, url: api.url(segments: ["limit"]), method: "GET")
            #expect(response.status == 429 && response.retryAfter == 100)
            let bytes = Data(repeating: 42, count: 130_000)
            let echo = try await transport.send(api, url: api.url(segments: ["binary"]), method: "PUT", body: bytes)
            #expect(echo.status == 200 && echo.body == bytes)
        }
    }

    @Test func authorizationRecheckedBetweenTLSAndWrite() async throws {
        try await fixture { transport in
            for name in ["wrong", "origin"] {
                let api = try ServiceEndpoint(official: "https://\(name).test")
                do {
                    _ = try await transport.send(api, url: api.url(), method: "GET", beforeWrite: {
                        throw ComponentAdapterError.denied
                    })
                    Issue.record("A withdrawn authorization reached the server")
                } catch {
                    if name == "wrong" { #expect(error as? ServiceTransportError == .connection) }
                    else { #expect(error as? ComponentAdapterError == .denied) }
                }
            }
        }
    }

    @Test func finalRequestBytesAndEndShareOneFlush() async throws {
        // A peer can reply and close immediately after the advertised bytes.
        // At that point even a zero-byte write would hit a closed NIO sink.
        for body in [nil, Data(), Data(count: 1), Data(count: 65_536), Data(count: 65_537)] {
            let head = HTTPRequestHead(version: .http1_1, method: body == nil ? .GET : .PUT, uri: "/")
            var remaining = body?.count ?? 0
            var closed = false
            try await ServiceTransport.writeRequest(head, body: body) { parts in
                #expect(!closed)
                for part in parts {
                    if case .body(.byteBuffer(let bytes)) = part { remaining -= bytes.readableBytes }
                }
                closed = remaining == 0
                if case .end = parts.last { #expect(closed) } else { #expect(!closed) }
            }
            #expect(closed)
        }
    }

    @Test func noInheritedCredentials() async throws {
        try await fixture { transport in
            let api = try ServiceEndpoint(official: "https://origin.test")
            let headers = ["Authorization": "Bearer fixture", "Prefer": "hidden"]
            let url = try api.url(segments: ["start"])
            let hosts: Set<String> = ["download.test"]
            await #expect(throws: ServiceTransportError.redirect) {
                try await transport.send(api, url: url, method: "GET", headers: headers)
            }
            for path in ["loop", "cross"] {
                await #expect(throws: ServiceTransportError.redirect) {
                    try await transport.download(api, url: api.url(segments: [path]), headers: headers, ticketHosts: hosts, limit: 100)
                }
            }
            await #expect(throws: ServiceTransportError.request) {
                try await transport.ticket("https://download.test/final", hosts: hosts, headers: headers, limit: 100)
            }
            let final = try await transport.download(api, url: url, headers: headers, ticketHosts: hosts, limit: 100)
            #expect(final.body == Data("clean".utf8))
        }
    }

    @Test func untrustedCA() async throws {
        try await fixture("untrusted") { transport in
            let api = try ServiceEndpoint(official: "https://origin.test")
            await #expect(throws: ServiceTransportError.connection) {
                try await transport.send(api, url: api.url(), method: "GET")
            }
        }
    }

    @Test func cancelled() async throws {
        try await fixture { transport in
            let api = try ServiceEndpoint(official: "https://origin.test")
            let task = Task { try await transport.send(api, url: api.url(segments: ["slow"]), method: "GET") }
            try await Task.sleep(for: .milliseconds(150))
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
        }
    }

    @Test func bounded() async throws {
        try await fixture { transport in
            let api = try ServiceEndpoint(official: "https://origin.test")
            await #expect(throws: ServiceTransportError.limit) {
                try await transport.send(api, url: api.url(), method: "GET", limit: 1)
            }
            await #expect(throws: ServiceTransportError.response) {
                try await transport.send(api, url: api.url(segments: ["encoded"]), method: "GET")
            }
            await #expect(throws: ServiceTransportError.timeout) {
                try await transport.send(api, url: api.url(segments: ["slow"]), method: "GET", timeout: 1)
            }
        }
    }
}
#endif
