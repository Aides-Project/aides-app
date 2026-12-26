#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

private final class ArtifactPeer: URLProtocol, @unchecked Sendable {
    static let requestAccess = ArtifactAccess(workspaceID: UUID(), areaID: nil, chatID: UUID(),
        messageID: UUID(), reference: .init(id: UUID(), revision: 1), purpose: .display)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.path == "/api/v1/chat/artifacts", request.httpMethod == "POST",
              request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic",
              request.value(forHTTPHeaderField: ChatPresentationProtocol.header) == ChatPresentationProtocol.version
        else {
            client?.urlProtocol(self, didFailWithError: ServerError.invalidResponse)
            return
        }
        let data = Data("text".utf8)
        let mode = url.host?.split(separator: ".").first
        let descriptor = ArtifactDescriptor(access: Self.requestAccess, format: mode == "spoof" ? .png : .text,
            byteCount: data.count, sha256: ArtifactFormat.digest(data), expiresAt: mode == "expired" ? .distantPast : nil)
        let status = mode == "revoked" ? 401 : 200
        guard let encoded = try? JSONEncoder().encode(descriptor),
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: [
                  "Content-Type": "application/octet-stream",
                  "Content-Length": mode == "size" ? "100000000" : String(data.count),
                  ArtifactDescriptor.header: encoded.base64EncodedString()
              ]) else {
            client?.urlProtocol(self, didFailWithError: ServerError.invalidResponse)
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: mode == "changed" ? Data("DATA".utf8) : data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
@Test func artifactDownloadRejectsBadResponsesAndRetiredLeases() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [ArtifactPeer.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    let lease = ConnectionRequests(revoked: {})
    func client(_ mode: String) throws -> ServerClient {
        ServerClient(endpoint: try ServerEndpoint("https://\(mode).example.invalid"),
                     credential: AccountCredential(token: "synthetic", deviceID: UUID()), requests: lease)
    }
    try await ServerClient.$testSession.withValue(session) {
        let access = ArtifactPeer.requestAccess
        let response = try await client("valid").artifact(access)
        #expect(response.data == Data("text".utf8))
        for host in ["changed", "size", "spoof", "expired"] {
            do {
                _ = try await client(host).artifact(access)
                Issue.record("Accepted a malformed artifact response")
            } catch ServerError.invalidResponse {}
        }
        do {
            _ = try await client("revoked").artifact(access)
            Issue.record("Accepted a revoked session")
        } catch is CancellationError {}
        do {
            _ = try await client("valid").artifact(access)
            Issue.record("Reused a retired lease")
        } catch is CancellationError {}
    }
}
#endif
