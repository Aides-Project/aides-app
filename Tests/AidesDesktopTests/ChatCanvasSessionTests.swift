#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

private final class CanvasResponsePeer: URLProtocol, @unchecked Sendable {
    static let reference = ArtifactRef(id: UUID(), revision: 1)
    static let id = UUID()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.path == "/api/v1/chat/canvas/event", request.httpMethod == "POST",
              request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic",
              request.value(forHTTPHeaderField: ChatPresentationProtocol.header) == ChatPresentationProtocol.version else {
            client?.urlProtocol(self, didFailWithError: ServerError.invalidResponse)
            return
        }
        let mode = url.host?.split(separator: ".").first
        let data = Data((mode == "bounds" ? #"{"state":{"n":50}}"# : #"{"state":{"n":5}}"#).utf8)
        let receipt = CanvasSessionReceipt(sessionID: Self.id, reference: Self.reference, sequence: 1,
                                           expiresAt: mode == "expired" ? .distantPast : nil)
        guard let encoded = try? JSONEncoder().encode(receipt),
              let response = HTTPURLResponse(url: url, statusCode: mode == "revoked" ? 401 : 200,
                                             httpVersion: "HTTP/1.1", headerFields: [
                "Content-Type": "application/json",
                "Content-Length": mode == "large" ? "100000000" : String(data.count),
                CanvasSessionReceipt.header: encoded.base64EncodedString(),
                ChatPresentationProtocol.header: mode == "legacy" ? "0" : ChatPresentationProtocol.version
              ]) else {
            client?.urlProtocol(self, didFailWithError: ServerError.invalidResponse)
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
@Test func canvasClientChecksFramesAndRetiredConnection() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [CanvasResponsePeer.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    let lease = ConnectionRequests(revoked: {})
    let work = CanvasWork(title: "Test", purpose: "Example", summary: "Test", interaction: "Slide",
                          controls: [.init(id: "n", kind: .slider, label: "n", min: 0, max: 10)],
                          initialState: .object(["n": .number(2)]), script: "return {state};")
    let event = CanvasSessionEvent(sessionID: CanvasResponsePeer.id, reference: CanvasResponsePeer.reference,
                                   event: .init(id: "n", value: .number(5), sequence: 1))
    func send(_ mode: String) async throws -> CanvasFrame {
        let client = ServerClient(endpoint: try ServerEndpoint("https://\(mode).example.invalid"),
                                  credential: AccountCredential(token: "synthetic", deviceID: UUID()), requests: lease)
        return try await client.canvasFrame("event", body: event, work: work).1
    }
    try await ServerClient.$testSession.withValue(session) {
        let good = try await send("valid")
        #expect(good.state["n"] == .number(5))
        for mode in ["large", "expired", "legacy", "bounds"] {
            do {
                _ = try await send(mode)
                Issue.record("Accepted an invalid canvas response")
            } catch is CanvasValidationError {
                #expect(mode == "bounds")
            } catch ServerError.invalidResponse {
                #expect(mode != "bounds")
            }
        }
        for mode in ["revoked", "valid"] {
            do {
                _ = try await send(mode)
                Issue.record("Accepted a retired connection")
            } catch is CancellationError {}
        }
    }
}
#endif
