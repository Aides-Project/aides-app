#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

/// Opt in with a locally built AidesServer binary. The server and both paired
/// identities are temporary. Never open a browser or supply an exchangeable code.
@MainActor struct ModelAuthorizationTransportTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_MODEL_AUTH_SERVER"] != nil),
          .timeLimit(.minutes(1)))
    func pairedFlowIsolation() async throws {
        let binary = try #require(ProcessInfo.processInfo.environment["AIDES_MODEL_AUTH_SERVER"])
        let root = FileManager.default.temporaryDirectory.appending(path: "test-model-flow-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let reserve = try await OAuthLoopbackReceiver(.chatGPT)
        let port = reserve.port
        let endpoint = try ServerEndpoint("http://127.0.0.1:\(port)")
        let template = ServerClient(endpoint: endpoint)
        func command(_ verb: String) -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: binary)
            process.environment = [
                "AIDES_DATA_DIR": root.appending(path: "data").path,
                "AIDES_MODEL_CACHE_DIR": root.appending(path: "cache").path,
                "AIDES_HOST": "127.0.0.1", "AIDES_PORT": String(port),
                "HOME": root.path, "PATH": "/usr/bin:/bin"
            ]
            process.currentDirectoryURL = root
            process.arguments = [verb]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            return process
        }
        reserve.close()
        let host = command("serve")
        try host.run()
        defer {
            if host.isRunning { host.terminate() }
            host.waitUntilExit()
        }
        struct Health: Decodable { let status: String }
        var ready = false
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(100))
            try #require(host.isRunning)
            if let _: Health = try? await template.get(["health"]) { ready = true; break }
        }
        try #require(ready && host.isRunning)

        func pair(_ label: String) async throws -> ServerClient {
            let invite = command("invite")
            let pipe = Pipe()
            invite.standardOutput = pipe
            try invite.run()
            invite.waitUntilExit()
            try #require(invite.terminationStatus == 0 && host.isRunning)
            let data = try pipe.fileHandleForReading.readToEnd() ?? Data()
            let invitation = String(decoding: data, as: UTF8.self).trimmed
            let user: AccountCredential = try await template.post(["pair"], body: ["code": invitation, "name": label])
            return ServerClient(endpoint: endpoint, credential: user, requests: ConnectionRequests(revoked: {}))
        }
        let a = ChatGPTBrowserSignIn.server(try await pair("Studio fixture"))
        let b = ChatGPTBrowserSignIn.server(try await pair("Book fixture"))
        let one = try await OAuthLoopbackReceiver(.chatGPT)
        let two = try await OAuthLoopbackReceiver(.chatGPT)
        defer { one.close(); two.close() }
        let first = try await a.start(.init(port: one.port, replacing: nil))
        let second = try await b.start(.init(port: two.port, replacing: nil))
        try ChatGPTBrowserSignIn.validate(first.url)
        try ChatGPTBrowserSignIn.validate(second.url)
        try one.arm(authorizationURL: first.url)
        try two.arm(authorizationURL: second.url)
        #expect(try await a.status(first.id).status == .pending)
        #expect(try await b.status(second.id).status == .pending)
        do {
            _ = try await b.status(first.id)
            Issue.record("The second device read a different device’s pending operation")
        } catch ServerError.response(404, _) {}
        await b.cancel(first.id)
        #expect(try await a.status(first.id).status == .pending)
        await a.cancel(first.id)
        #expect(try await a.status(first.id).status == .cancelled)
        #expect(try await b.status(second.id).status == .pending)

        // Validate the real HTTP shape with a refusal. There is no code to redeem.
        let fields = try #require(URLComponents(url: second.url, resolvingAgainstBaseURL: false)?.queryItems)
        let state = try #require(fields.first { $0.name == "state" }?.value)
        let raw = "/auth/callback?state=" + state + "&error=access_denied"
        let form = ChatGPTBrowserSignIn.Finish(state: state, code: nil, clientID: nil,
                                              issuer: nil, denied: true, callbackTarget: raw)
        do {
            _ = try await b.finish(second.id, form)
            Issue.record("Denied sign-in succeeded")
        } catch ServerError.response(400, _) {}
        #expect(try await b.status(second.id).status == .failed)
        let after = try await b.reload()
        #expect(after.cloudConnections?.isEmpty != false)
    }
}
#endif
