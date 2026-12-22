#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct OutlookTests {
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
            .appending(path: "Fixtures/Transport/outlook.py")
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

    static let client = UUID(uuidString:"11111111-1111-4111-8111-111111111111")!
    static let subject = "22222222-2222-4222-8222-222222222222:A"

    @Test func delegated() async throws {
        #expect(throws:ComponentAdapterError.unavailable) { try OutlookOAuth.profile(nil) }
        #expect(try OutlookOAuth.requested(["mail.attachment"]) == ["Mail.Read","User.Read","openid","offline_access"])
        #expect(try OutlookOAuth.requested(["mail.draft","mail.send"]).contains("Mail.ReadWrite"))
        #expect(throws:ComponentAdapterError.denied) { try OutlookOAuth.requested(["mail.sync"]) }
        try await loopback { peer in
            let provider = try OutlookOAuth.profile(Self.client)
            let callback = try await OAuthCallback(provider:provider,expiry:.now + .seconds(30))
            defer { callback.close() }
            for subject in [Self.subject, "9188040d-6c67-4c5b-b112-36a304b66dad:A"] {
                try peer.scenario(subject == Self.subject ? "normal" : "personal")
                let account = try HostAccount.decode(.object(["id":.id(UUID()),"generation":.id(UUID()),
                    "workspace":.id(UUID()),"owner":.id(UUID()),"installation":.id(UUID()),
                    "entry":.string("outlook"),"declaration":.string("outlook"),"origin":.string(OutlookOAuth.origin),
                    "name":.string("Test"),"subject":.string(subject),"method":.string("oauth"),
                    "privateNetwork":.bool(false),"permissions":.array([.string("mail.list")])]))
                let (url, registration) = try await provider.begin(account,callback:callback,transport:peer.transport)
                #expect(url.absoluteString.contains("code_challenge_method=S256"))
                #expect(url.absoluteString.contains("Mail.ReadBasic") && !url.absoluteString.contains("Mail.Send"))
                let grant = try await provider.exchange(.code("approved",callback),account:account,
                                                        registration:registration,transport:peer.transport)
                let refreshed = try await provider.exchange(.refresh(try #require(grant.refresh)),account:account,
                                                            registration:registration,transport:peer.transport)
                #expect(refreshed.refresh == "updated")
                for scenario in ["tenantdeny","bad","extra","account",subject == Self.subject ? "personal" : "normal"] {
                    try peer.scenario(scenario)
                    await #expect(throws:ComponentAdapterError.denied) {
                        try await provider.exchange(.refresh("initial"),account:account,
                                                    registration:registration,transport:peer.transport)
                    }
                }
            }
        }
    }
}
#endif
