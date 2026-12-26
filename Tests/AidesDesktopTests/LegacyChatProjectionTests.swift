import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct LegacyChatProjectionTests {
    @Test func unnegotiatedHostCanOnlySupplyDurableText() throws {
        let secret = Message("Expired", role: .assistant)
            .displaying("Temporary answer", until: Date.now.addingTimeInterval(60))
        let block = MessageBlock(id: "b1", kind: "code", fallback: "Example", text: "let x = 0")
        let rich = Message("Summary", role: .assistant, presentation: .init(blocks: [block]))
        let payload = try AppJSON.encoder().encode([secret, rich])
        let decoder = AppJSON.decoder()
        decoder.userInfo[.legacyChatProjection] = true
        let old = try decoder.decode([Message].self, from: payload)
        #expect(old.map(\.text) == ["Expired", "Summary"])
        #expect(old.allSatisfy { $0.privateReplyExpiry == nil && $0.presentation == nil })
        let current = try AppJSON.decoder().decode([Message].self, from: payload)
        #expect(current[0].text == "Temporary answer")
        #expect(current[1].presentation == rich.presentation)
    }
}

#if DEBUG
private final class ChatProjectionPeer: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url, url.host == "127.0.0.1",
              request.value(forHTTPHeaderField: ChatPresentationProtocol.header) == "1",
              request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic" else {
            client?.urlProtocol(self, didFailWithError: ServerError.invalidResponse)
            return
        }
        var headers = [String: String]()
        if url.lastPathComponent != "legacy" {
            headers[ChatPresentationProtocol.header] = url.lastPathComponent == "current" ? "1" : "2"
        }
        let message = Message("Expired", role: .assistant)
            .displaying("Temporary answer", until: Date.now.addingTimeInterval(60))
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

extension LegacyChatProjectionTests {
    @Test @MainActor func transportRequiresTheNegotiatedVersionOnEveryResponse() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ChatProjectionPeer.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = try ServerClient(endpoint: ServerEndpoint("http://127.0.0.1:8317"),
                                      credential: .init(token: "synthetic", deviceID: UUID()))
        try await ServerClient.$testSession.withValue(session) {
            for path in ["current", "legacy", "future", "current"] {
                let result: Message = try await client.get([path])
                #expect(result.text == (path == "current" ? "Temporary answer" : "Expired"))
                #expect((result.privateReplyExpiry != nil) == (path == "current"))
            }
        }
    }
}
#endif
