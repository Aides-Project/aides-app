#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

private final class ProjectEditTransportPeer: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "127.0.0.1",
              request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic",
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                             headerFields: [ProjectEditProtocol.header: "1"]) else {
            client?.urlProtocol(self, didFailWithError: ServerError.invalidResponse)
            return
        }
        let offered = [ChatPresentationProtocol.header, ChatPresentationProtocol.turnHeader, ProjectEditProtocol.header]
            .map { request.value(forHTTPHeaderField: $0) ?? "-" }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        do { client?.urlProtocol(self, didLoad: try JSONEncoder().encode(offered)) }
        catch { client?.urlProtocol(self, didFailWithError: error); return }
        client?.urlProtocolDidFinishLoading(self)
    }
}

struct ProjectEditTransportTests {
    @MainActor @Test func chatRequiresPresentationButDeviceAndHistoryAreIndependent() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ProjectEditTransportPeer.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = try ServerClient(endpoint: ServerEndpoint("http://127.0.0.1:8317"),
                                      credential: .init(token: "synthetic", deviceID: UUID()))
        try await ServerClient.$testSession.withValue(session) {
            let id = UUID().uuidString
            for prefix in ["chats", "threads"] {
                for suffix in ["messages", "attachment-messages"] {
                    let headers: [String] = try await client.post([prefix, id, suffix], body: ["text": "sample"])
                    #expect(headers == (ChatPresentationMode.enabled ? ["1", "1", "1"] : ["-", "-", "-"]))
                }
            }
            for route in [["project-edit-device"], ["project-edit-devices"], ["resource-choices"],
                          ["tasks", id, "edit-results"], ["tasks", id, "edit-results", "history"],
                          ["projects", id, "edit-folder"]] {
                let headers: [String] = try await client.get(route)
                #expect(headers == (ChatPresentationMode.enabled ? ["1", "1", "1"] : ["-", "-", "1"]))
            }
        }
    }
}
#endif
