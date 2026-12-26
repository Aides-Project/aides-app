import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct GroupServiceParityTests {
    /// Both sessions are valid. A desktop proof cannot replace a component
    /// grant, and a peer cannot claim another client's pending operation.
    @Test func desktopAndPeerNeedTheSameServiceAuthority() async throws {
        try await WorkspaceSessionTests.isolated { app, service in
            let desktop = try await service.pair(code: service.host.createInvite(), name: "Same name")
            let peer = try await service.pair(code: service.host.createInvite(), name: "Same name")
            let workspace = try #require(await service.store.snapshot().workspaceID)
            var registration = DeviceCall(.register, workspace: workspace)
            registration.profile = .init(desktop.deviceID, alias: "Studio", enabled: false)
            registration.localProof = try service.host.createDesktopProof(workspace: workspace, device: desktop.deviceID)
            let registered = try await service.deviceCall(registration, device: desktop.deviceID)
            try #require(registered.board.host == desktop.deviceID)

            let before = await service.store.snapshot()
            let revision = CJ.int(before.contextRevision ?? 0)
            let installation = CJ.id(UUID()), flow = CJ.id(UUID())
            let report: [String: CJ] = [
                "area": .id(UUID()), "installation": installation, "generation": .id(UUID()),
                "days": .int(7), "presentationVersions": .array([.int(4)])
            ]
            let health = report.merging([
                "revision": revision, "metric": .string("sleep"), "through": .string("2026-03-02"),
                "sources": .array([.object([
                    "provider": .string("polar"), "binding": .id(UUID()), "version": .int(1),
                    "connector": .id(UUID()), "connectorVersion": .int(1), "connection": .id(UUID())
                ])])
            ]) { _, new in new }
            let analytics = report.merging([
                "endDate": .string("2026-03-02"), "sources": .object(["ga4": .object([
                    "binding": .id(UUID()), "version": .int(1), "resource": .string("1/2")
                ])])
            ]) { _, new in new }
            let requests: [String: [String: CJ]] = [
                "healthReview": health,
                "websiteComparison": analytics,
                "metImage": ["approval": .id(UUID()), "objectID": .string("123")],
                "nextcloudBegin": ["confirmed": .bool(false)],
                "nextcloudPoll": ["flow": flow, "revision": revision],
                "nextcloudCancel": ["flow": flow],
                "nextcloudChoices": ["installation": installation, "revision": revision,
                                     "entry": .string("nextcloud"), "connection": .id(UUID())]
            ]
            let endpoint = "/api/v1/components/manage"
            for client in [desktop, peer] {
                let control = try await WorkspaceSessionTests.send(app, .POST, endpoint, token: client.token,
                    body: AppJSON.encoder().encode(["action": "revision"]))
                try #require(control.status == .ok)
                let value = try AppJSON.decoder().decode(CJ.self, from: #require(control.body.data))
                #expect(value["revision"] == revision)
                for (action, var fields) in requests {
                    fields["action"] = .string(action)
                    fields["workspaceID"] = .id(workspace)
                    let result = try await WorkspaceSessionTests.send(app, .POST, endpoint, token: client.token,
                        body: AppJSON.encoder().encode(fields))
                    #expect(result.status == .forbidden, "Missing service authorization for \(action)")
                }
            }
            let after = await service.store.snapshot()
            #expect(after.app.revision == before.app.revision)
            #expect(after.contextRevision == before.contextRevision)
            #expect(after.components.connections.isEmpty && after.components.receipts.isEmpty)
            #expect(after.context.metImages.isEmpty && after.context.pageResults.isEmpty)
        }
    }
}
