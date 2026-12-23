#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct OAuthGrantTests {
    @Test func failedVerificationRevokesIssuedGrant() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        let server = Process(), pipe = Pipe()
        let script = URL(filePath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"Fixtures/Transport/loopback.py")
        server.executableURL = URL(filePath:"/usr/bin/python3")
        server.arguments = ["-I",script.path,"oauth"]
        server.currentDirectoryURL = root
        server.standardOutput = pipe
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { stopLoopbackServer(server) }
        let line = String(decoding:pipe.fileHandleForReading.availableData,as:UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in:.whitespacesAndNewlines)))
        let anchor = try Data(contentsOf:root.appending(path:"ca.der"))
        let transport = ServiceTransport(loopbackTestAnchor:anchor,port:port)
        let provider = try OAuthProvider(id:"demo",origin:"https://example.org",declaration:"main",
            authorize:"https://origin.test/authorize",token:"https://origin.test/token",
            revoke:"https://origin.test/revoke",client:.registered("sample"),scopes:["list","details"]) {
                try $0.response.field("principal")
            }
        let f = try await AccountFixture(root.appending(path:"workspace"))
        var fields = f.registration
        fields["method"] = .string("oauth")
        let account = try HostAccount(registration:.object(fields),id:UUID(),generation:UUID(),
                                      owner:f.owner.id,state:await f.service.store.snapshot(),oauth:true)
        let callback = try await OAuthCallback(provider:provider,expiry:.now + .seconds(30))
        defer { callback.close() }
        let (_,registration) = try await provider.begin(account,callback:callback,transport:transport)
        let challenge = OAuthProvider.challenge(callback.verifier) + "\n" + callback.redirect
        try Data(challenge.utf8).write(to:root.appending(path:"challenge"))
        try Data("wrong-user".utf8).write(to:root.appending(path:"scenario"))
        await #expect(throws:ComponentAdapterError.denied) {
            try await provider.exchange(.code("code+=&",callback),account:account,
                                        registration:registration,transport:transport)
        }
        #expect(try String(contentsOf:root.appending(path:"revoke"),encoding:.utf8) == "old")
        #expect(await f.service.store.snapshot().components.connections.isEmpty)
    }
}
#endif
