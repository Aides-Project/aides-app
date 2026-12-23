#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension OAuthGrantTests {
    // A successful revoke of a *previous* refresh token proves nothing about
    // a replacement that may have been issued just before the connection died.
    @Test(arguments: ["normal", "lost"])
    func revocationAfterRestartReportsOnlyKnownRotationResults(_ scenario: String) async throws {
        try await fixture { root, transport in
            let f = try await AccountFixture(root.appending(path: "workspace"))
            let sibling = try await f.connect()
            let signer = OAuthDeliveryTests.Signer()
            let store = f.service.store
            let package = try await OAuthChannelTests.install(signer, service: f.service, device: f.owner.id)
            let sample = Example(workspace: sibling.workspace, installation: try #require(package.installation),
                                 owner: f.owner.id)
            let account = try sample.account("trusted-user")
            let initial = try await sample.authorize(root, transport, scenario)
            try await store.update { state in
                try f.vault.stage(initial, for: account)
                state.components.connections[account.id] = try CJ.encoding(account)
            }
            let coordinator = OAuthCoordinator(transport: transport)
            let host = f.service.host
            if scenario == "lost" {
                await #expect(throws: (any Error).self) {
                    try await coordinator.credential(account, host: host, store: store, check: {})
                }
                #expect(try f.vault.read(account).refreshPending == true)
            } else {
                let refreshed = try await coordinator.credential(account, host: host, store: store, check: {})
                #expect(refreshed.version != initial.version)
            }

            let reopened = try await OAuthDelivery.$testKeys.withValue(signer.keys) {
                try await AidesService(host: host)
            }
            let gateway = OperationGateway(registry: ComponentRegistry(workspace: host.directory))
            try await OAuthCoordinator.$current.withValue(OAuthCoordinator(transport: transport)) {
                let state = await reopened.store.snapshot()
                try #require(state.oauthEpoch("demo") == 1)
                let request = CJ.object(["action": .string("disconnect"), "connection": .id(account.id),
                                         "workspaceID": .id(account.workspace),
                                         "revision": .int(state.contextRevision ?? 0)])
                let receipt = try await gateway.manage(request, device: f.remote.id, service: reopened)
                #expect(receipt["local"] == .string("disconnected"))
                #expect(receipt["provider"] == .string(scenario == "lost" ? "unconfirmed" : "accepted"))
            }
            #expect(try String(contentsOf: root.appending(path: "count"), encoding: .utf8) == "1")
            let revoked = try String(contentsOf: root.appending(path: "revoke"), encoding: .utf8)
            #expect(revoked == (scenario == "lost" ? "old" : "latest"))
            let state = await reopened.store.snapshot()
            #expect(state.components.connections[account.id] == nil)
            #expect(throws: ComponentAdapterError.self) { try f.vault.read(account) }
            #expect(state.components.connections[sibling.id] != nil)
            #expect(try f.vault.read(sibling).oauth == nil)
        }
    }
}
#endif
