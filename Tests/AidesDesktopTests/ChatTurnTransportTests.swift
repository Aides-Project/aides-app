#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

private final class TurnProjectionPeer: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "127.0.0.1",
              request.value(forHTTPHeaderField: ChatPresentationProtocol.header) == "1",
              request.value(forHTTPHeaderField: ChatPresentationProtocol.turnHeader) == "1",
              request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic" else {
            client?.urlProtocol(self, didFailWithError: ServerError.invalidResponse)
            return
        }

        var headers = [String: String]()
        if url.lastPathComponent != "missing-base" { headers[ChatPresentationProtocol.header] = "1" }
        if url.lastPathComponent != "old" {
            headers[ChatPresentationProtocol.turnHeader] = url.lastPathComponent == "future" ? "2" : "1"
        }
        var message = Message("Reply", role: .assistant)
        message.turnIdentity = ChatTurnIdentity(workspaceID: UUID(), areaID: nil, projectID: nil,
                                               chatID: UUID(), originMessageID: UUID(),
                                               taskID: message.id, attemptID: UUID())
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers),
              let data = try? AppJSON.encoder().encode(message) else {
            client?.urlProtocol(self, didFailWithError: ServerError.invalidResponse)
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

struct ChatTurnTransportTests {
    @MainActor @Test(.enabled(if: ChatPresentationMode.enabled))
    func responseMustAcknowledgeTheTurnProtocolEachTime() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TurnProjectionPeer.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = try ServerClient(endpoint: ServerEndpoint("http://127.0.0.1:8317"),
                                      credential: .init(token: "synthetic", deviceID: UUID()))
        try await ServerClient.$testSession.withValue(session) {
            for path in ["current", "old", "missing-base", "future", "current"] {
                let answer: Message = try await client.get([path])
                #expect(answer.text == "Reply")
                #expect((answer.turnIdentity?.taskID == answer.id) == (path == "current"))
            }
        }
    }
}
#endif
