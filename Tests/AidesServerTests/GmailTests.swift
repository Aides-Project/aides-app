#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct GmailTests {
    struct Peer {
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
            .appending(path: "Fixtures/Transport/gmail.py")
        server.executableURL = URL(filePath: "/usr/bin/python3")
        server.arguments = ["-I", script.path]
        server.currentDirectoryURL = root
        server.standardOutput = pipe
        try server.run()
        defer { stopLoopbackServer(server) }
        let line = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in: .whitespacesAndNewlines)))
        let anchor = try Data(contentsOf: root.appending(path: "ca.der"))
        let peer = Peer(root: root, transport: ServiceTransport(loopbackTestAnchor: anchor, port: port))
        try peer.scenario("normal")
        try await body(peer)
    }

    static let client = "123-fixture.apps.googleusercontent.com"
    static let subject = "1234567890"

    @Test func permissions() throws {
        #expect(GmailOAuth.installed == nil)
        #expect(!OAuthProvider.installed.contains { $0.id == "gmail" })
        let root = GmailOAuth.prefix
        #expect(try GmailOAuth.requested(["mail.send"]) == ["openid",root+"userinfo.email",root+"gmail.send"])
        #expect(try GmailOAuth.requested(["mail.draft","mail.send"]) == ["openid",root+"userinfo.email",root+"gmail.compose"])
        #expect(try GmailOAuth.requested(["mail.list"]) == ["openid",root+"gmail.readonly"])
        #expect(try GmailOAuth.requested(["mail.folderDelete"]) == ["openid",root+"gmail.labels"])
        #expect(try GmailOAuth.requested(GmailOAuth.permissions) == ["openid",root+"userinfo.email",root+"gmail.modify"])
        for key in ["mail.agent","mail.cloud","mail.local","mail.sync"] {
            #expect(throws:ComponentAdapterError.denied) { try GmailOAuth.requested(["mail.list",key]) }
        }
    }

    @Test func delegated() async throws {
        try await loopback { peer in
            let provider = try GmailOAuth.profile(Self.client)
            let callback = try await OAuthCallback(provider:provider,expiry:.now + .seconds(30))
            defer { callback.close() }
            let account = try HostAccount.decode(.object(["id":.id(UUID()),"generation":.id(UUID()),
                "workspace":.id(UUID()),"owner":.id(UUID()),"installation":.id(UUID()),
                "entry":.string("gmail"),"declaration":.string("gmail"),"origin":.string(GmailOAuth.origin),
                "name":.string("Test"),"subject":.string(Self.subject),"method":.string("oauth"),
                "privateNetwork":.bool(false),"permissions":.array([.string("mail.list")])]))
            let (url, registration) = try await provider.begin(account,callback:callback,transport:peer.transport)
            #expect(url.absoluteString.contains("code_challenge_method=S256"))
            #expect(url.absoluteString.contains("gmail.readonly") && !url.absoluteString.contains("gmail.send"))
            let grant = try await provider.exchange(.code("approved",callback),account:account,
                                                   registration:registration,transport:peer.transport)
            let refreshed = try await provider.exchange(.refresh(try #require(grant.refresh)),account:account,
                                                       registration:registration,transport:peer.transport)
            #expect(refreshed.refresh == "initial")
            #expect(await provider.withdraw(refreshed,for:account,transport:peer.transport) == "accepted")
            for scenario in ["denied","extra","account"] {
                try peer.scenario(scenario)
                await #expect(throws:ComponentAdapterError.denied) {
                    try await provider.exchange(.refresh("initial"),account:account,registration:registration,transport:peer.transport)
                }
            }
        }
    }
}
#endif
