#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct FastmailTests {
    private struct Peer {
        let root: URL
        let transport: ServiceTransport

        func scenario(_ value: String) throws {
            try Data(value.utf8).write(to: root.appending(path: "scenario"))
        }

    }

    private func loopback(_ body: (Peer) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = Process(), pipe = Pipe()
        let script = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/Transport/fastmail.py")
        server.executableURL = URL(filePath: "/usr/bin/python3")
        server.arguments = ["-I", script.path]
        server.currentDirectoryURL = root
        server.standardOutput = pipe
        try server.run()
        defer { server.terminate(); server.waitUntilExit() }
        let line = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in: .whitespacesAndNewlines)))
        let anchor = try Data(contentsOf: root.appending(path: "ca.der"))
        let peer = Peer(root: root, transport: ServiceTransport(loopbackTestAnchor: anchor, port: port))
        try peer.scenario("normal")
        try await body(peer)
    }

    @Test func registration() async throws {
        try await loopback { peer in
            let provider = try #require(OAuthProvider.installed.first { $0.id == "fastmail" })
            let callback = try await OAuthCallback(provider: provider, expiry: .now + .seconds(30))
            defer { callback.close() }
            func account(_ scopes: [String]) throws -> HostAccount {
                try HostAccount.decode(.object(["id":.id(UUID()), "generation":.id(UUID()),
                    "workspace":.id(UUID()), "owner":.id(UUID()), "installation":.id(UUID()),
                    "entry":.string("fastmail"), "declaration":.string("fastmail"), "origin":.string(JMAPSession.origin),
                    "name":.string("Test"), "subject":.string("A"), "method":.string("oauth"),
                    "privateNetwork":.bool(false), "permissions":.array(scopes.map(CJ.string))]))
            }
            let reader = try account(["mail.list"])
            let (url, registration) = try await provider.begin(reader, callback: callback, transport: peer.transport)
            #expect(url.absoluteString.contains("code_challenge_method=S256"))
            #expect(!url.absoluteString.contains("submission"))
            let sender = try account(["mail.send"])
            let (sendURL, _) = try await provider.begin(sender, callback: callback, transport: peer.transport)
            #expect(sendURL.absoluteString.contains("submission"))
            let grant = try await provider.exchange(.code("approved", callback), account: reader,
                                                     registration: registration, transport: peer.transport)
            let next = try await provider.exchange(.refresh(try #require(grant.refresh)), account: reader,
                                                    registration: registration, transport: peer.transport)
            #expect(next.refresh == "updated")
            #expect(await provider.withdraw(next, for: reader, transport: peer.transport) == "accepted")
            try peer.scenario("extra")
            await #expect(throws: ComponentAdapterError.denied) {
                try await provider.exchange(.code("approved", callback), account: reader,
                                             registration: registration, transport: peer.transport)
            }
            try peer.scenario("foreign")
            await #expect(throws: ComponentAdapterError.denied) {
                try await provider.begin(reader, callback: callback, transport: peer.transport)
            }
        }
    }
}
#endif
