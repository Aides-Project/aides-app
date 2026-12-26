#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

/// Run in a separate process. Never toggle the production flag mid-session.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["AIDES_DISABLE_PRESENTATION"] == "1"))
@MainActor
struct ChatPresentationModeTests {
    @Test func textOnlyTransportStillAuthenticatesAndIgnoresUnsolicitedDisplayFields() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TextOnlyPeer.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = ServerClient(endpoint: try ServerEndpoint("https://text-only.example.invalid"),
                                  credential: .init(token: "synthetic", deviceID: UUID()),
                                  requests: ConnectionRequests(revoked: {}))
        try await ServerClient.$testSession.withValue(session) {
            let messages: [Message] = try await client.get(["state"])
            #expect(messages.map(\.text) == ["Summary", "Private placeholder"])
            #expect(messages.allSatisfy { $0.privateReplyExpiry == nil && $0.presentation == nil })
            let task = UUID()
            for path in [["chat", task.uuidString, "cards"], ["chat", "canvas", "origin"],
                         ["chat", "canvas", "revise"], ["chat", "artifacts"]] {
                do {
                    let _: [Message] = try await client.get(path)
                    Issue.record("Unexpected display request")
                } catch is CancellationError {}
            }
            let access = ArtifactAccess(workspaceID: UUID(), areaID: nil, chatID: UUID(), messageID: task,
                                        reference: ArtifactRef(id: UUID(), revision: 1), purpose: .display)
            do {
                _ = try await client.artifact(access)
                Issue.record("Unexpected artifact download")
            } catch is CancellationError {}
            #expect(ChatPresentationMode.allows(["chat", "canvas", "stop"]))
            #expect(ChatPresentationMode.allows(["tasks", task.uuidString, "progress"]))
            #expect(ChatPresentationMode.allows(["chats", task.uuidString, "approval"]))
        }
    }
}

private final class TextOnlyPeer: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url, url.path == "/api/v1/state",
              request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic",
              request.value(forHTTPHeaderField: ChatPresentationProtocol.header) == nil else {
            client?.urlProtocol(self, didFailWithError: ServerError.invalidResponse)
            return
        }
        let reply = Message("Summary", role: .assistant, presentation: .init(blocks: [
            .init(id: "b", kind: "code", fallback: "Code", text: "let x = 1")
        ]))
        let secret = Message("Private placeholder", role: .assistant)
            .displaying("Temporary content", until: Date.now.addingTimeInterval(60))
        let headers = [ChatPresentationProtocol.header: ChatPresentationProtocol.version]
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers),
              let data = try? AppJSON.encoder().encode([reply, secret]) else {
            client?.urlProtocol(self, didFailWithError: ServerError.invalidResponse)
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}
#endif
