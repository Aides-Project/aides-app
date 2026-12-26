import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupX03aLoginTests {
    private let base = "https://origin.test:8443/cloud"
    private let flow = "/login/v2/flow/fake-browser-only-1234"
    private let poll = "/login/v2/poll"

    private func challenge(_ login: String, _ endpoint: String) throws -> NextcloudLogin.Challenge {
        let body: CJ = .object(["login": .string(login), "poll": .object([
            "endpoint": .string(endpoint), "token": .string("fake-host-only-5678")])])
        let response = ServiceResponse(status: 200, headers: [:], body: try JSONEncoder().encode(body))
        return try NextcloudLogin.Challenge(response, site: ServiceInstance(bound: base, privateNetwork: false))
    }

    @Test func pinsBothBrowserAndPollAddresses() throws {
        let clean = try challenge(base + flow, base + "/index.php" + poll)
        #expect(clean.login.absoluteString == base + flow)
        #expect(clean.poll.absoluteString == base + "/index.php" + poll)
        #expect(clean.body == Data("token=fake-host-only-5678".utf8))
        for bad in ["https://origin.test/cloud", "https://origin.test:8443", "https://download.test:8443/cloud",
                    base + "/..", base + "/%2e%2e", base + "/other", base + "/%2F", base + "?key=x"] {
            #expect(throws: (any Error).self) { try challenge(bad + flow, base + poll) }
            #expect(throws: (any Error).self) { try challenge(base + flow, bad + poll) }
        }
        #expect(throws: (any Error).self) { try challenge(base + flow + "?token=x", base + poll) }
        #expect(throws: (any Error).self) { try challenge(base + "/login/v2/flow/fake-host-only-5678", base + poll) }
    }

    @Test func uidAndLoginHaveSeparateRoles() throws {
        let auth = try NextcloudCredential(uid: "u1", login: "alias@example.test", password: "mock-pass")
        let decoded = try NextcloudCredential.decode(auth.secret, subject: "u1")
        #expect(decoded.authorization == "Basic " + Data("alias@example.test:mock-pass".utf8).base64EncodedString())
        #expect(!String(reflecting: decoded).contains("mock-pass"))
        #expect(throws: (any Error).self) { try NextcloudCredential.decode(auth.secret, subject: "u2") }
        #expect(throws: (any Error).self) { try NextcloudCredential.decode("manual", subject: "u1") }
        #expect(throws: (any Error).self) { try NextcloudCredential(uid: "u1", login: "a:b", password: "test") }
        for uid in ["", "..", "person/other", "%2F", "u\nser", "u\u{202E}id"] {
            #expect(throws: (any Error).self) { try NextcloudCredential(uid: uid, login: "a", password: "test") }
        }
        let path = try NextcloudRoot(uid: auth.uid, selector: "/Work Space/报告")
        #expect(path.parts == ["remote.php", "dav", "files", "u1", "Work Space", "报告"])
        for bad in ["", "dav", "//", "/x//y", "/../x", "/%2f", "/%252F", "/a?x", "/x/"] {
            #expect(throws: (any Error).self) { try NextcloudRoot(uid: "u1", selector: bad) }
        }
    }

    @Test func cancelledOrUnstartedFlowsNeverPoll() async throws {
        let login = try NextcloudLogin(bound: base, privateNetwork: false, check: {
            Issue.record("Unexpected transport after cancellation")
        })
        await #expect(throws: (any Error).self) { try await login.poll() }
        await login.cancel()
        await #expect(throws: (any Error).self) { try await login.begin() }
        await #expect(throws: (any Error).self) { try await login.poll() }
    }
}

#if DEBUG
extension GroupX03aLoginTests {
    func isolatedNextcloud(_ test: (URL, ServiceTransport) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = Process(), pipe = Pipe()
        let script = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/Transport/nextcloud_files.py")
        server.executableURL = URL(filePath: "/usr/bin/python3")
        server.arguments = ["-I", script.path]
        server.currentDirectoryURL = root
        server.standardOutput = pipe
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { stopLoopbackServer(server) }
        let line = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in: .whitespacesAndNewlines)))
        let anchor = try Data(contentsOf: root.appending(path: "ca.der"))
        let transport = ServiceTransport(loopbackTestAnchor: anchor, port: port)
        try await test(root, transport)
    }

    @Test func loginThroughProxyAndSelectFolder() async throws {
        try await isolatedNextcloud { _, transport in
            let login = try NextcloudLogin(bound: base, privateNetwork: false, transport: transport, check: {})
            let browser = try await login.begin()
            #expect(browser.absoluteString == base + "/login/v2/flow/synthetic-browser-only-5678")
            let waiting = try await login.poll()
            #expect(waiting == nil)
            let issued = try await login.poll()
            let credential = try #require(issued)
            #expect(credential.uid == "id1")
            await #expect(throws: (any Error).self) { try await login.poll() }
            let site = try ServiceInstance(bound: base, privateNetwork: false)
            let names = try await credential.folders(in: site, parent: "/", transport: transport, check: {})
            #expect(names == ["/Work Space"])
            try await credential.revoke(in: site, transport: transport, check: {})
        }
    }
}
#endif
