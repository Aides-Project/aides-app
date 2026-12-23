#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

/// Disposable loopback App Server with an isolated installation, one Area,
/// a verified host, and a separate paired device. No provider traffic.
struct ComponentCredentialFixture: Decodable {
    let port: UInt16
    let area, installation, workspaceID: UUID
    let host, peer: AccountCredential

    @MainActor func client(_ credentials: AccountCredential) throws -> ComponentClient {
        guard port > 1024, port != 8317 else { throw ServerError.invalidAddress }
        let endpoint = try ServerEndpoint("http://127.0.0.1:\(port)")
        let server = ServerClient(endpoint: endpoint, credential: credentials)
        return ComponentClient(area: area) { payload in
            try await server.post(["components","manage"], body: payload)
        }
    }
}

@MainActor struct ComponentHTTPLiveTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_HTTP_CREDENTIAL_FIXTURE"] != nil))
    func pairedGitHubAccountCanBeRotatedAndDisconnectedWithoutReadingIt() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_HTTP_CREDENTIAL_FIXTURE"])
        let f = try JSONDecoder().decode(ComponentCredentialFixture.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let host = try f.client(f.host), peer = try f.client(f.peer)
        await peer.refresh()
        let installed = try #require(peer.installations.first)
        try #require(peer.connections.isEmpty && installed.fieldID == f.installation.uuidString)
        let draft = ComponentAccountDraft(name: "Example", origin: "https://api.github.com")
        var registration = try #require(draft.fields(installation: installed.fieldID, entry: "repository",
                                                     choices: [], replacing: nil))
        registration["workspaceID"] = .string(f.workspaceID.uuidString)
        registration["secret"] = .string("synthetic-http-" + UUID().uuidString)
        try await peer.change("connect", registration, at: try #require(peer.revision))
        await host.refresh()
        let old = try #require(host.connections.first)
        #expect(old["method"] == nil && old["secret"] == nil && peer.connections == [old])
        let revision = try #require(host.revision)
        let review = try await host.accountReview(old, workspace: f.workspaceID, at: revision)
        #expect(review.legacyHTTP && review.allowsReplacement && review.status == .connected)
        try await host.replaceHTTPToken("synthetic-http-" + UUID().uuidString, review: review)
        await #expect(throws: ServerError.self) {
            try await peer.disconnectAccount(old, at: revision, workspace: f.workspaceID)
        }
        await peer.refresh(force: true)
        let changed = try #require(peer.connections.first)
        #expect(peer.connections.count == 1 && changed.fieldID != old.fieldID)
        #expect(changed["origin"] == old["origin"] && changed["entry"] == old["entry"])
        #expect(peer.catalog?.prettyJSON.contains("synthetic-http-") == false)
        let updated = try await peer.accountReview(changed, workspace: f.workspaceID, at: try #require(peer.revision))
        #expect(updated.status == .connected)
        _ = try await peer.disconnectAccount(changed, at: try #require(peer.revision), workspace: f.workspaceID)
        await host.refresh(force: true)
        #expect(host.connections.isEmpty && peer.connections.isEmpty)
    }
}
#endif
