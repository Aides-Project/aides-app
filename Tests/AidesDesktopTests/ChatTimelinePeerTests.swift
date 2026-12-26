#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
@Test func previewTimelineOnlyAcceptsOneDedicatedLoopbackPeer() throws {
    let workspace = Workspace(preview: true)
    let cursor = SyncCursor(workspaceID: UUID(), generation: UUID(), position: 0)
    let device = UUID()
    func peer(_ address: String) throws -> ServerClient {
        ServerClient(endpoint: try ServerEndpoint(address), credential: .init(token: "synthetic", deviceID: device),
                     requests: ConnectionRequests(revoked: {}))
    }
    for address in ["https://example.invalid:12345", ServerEndpoint.localAddress, "http://127.0.0.1:80"] {
        workspace.previewPeer(try peer(address), cursor: cursor)
        #expect(workspace.currentWorkspaceID == nil)
        #expect(throws: ServerError.self) { try workspace.authenticated() }
    }
    let valid = try peer("http://127.0.0.1:53127")
    workspace.previewPeer(valid, cursor: cursor)
    workspace.previewPeer(try peer("http://127.0.0.1:53128"),
                          cursor: .init(workspaceID: UUID(), generation: UUID(), position: 0))
    #expect(workspace.currentWorkspaceID == cursor.workspaceID)
    #expect(workspace.deviceID == device)
    #expect(try workspace.authenticated().belongsToSameLease(as: valid))
}
#endif
