import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct UpdateSessionTests {
    @Test func revokingTheRequestingDeviceWithholdsItsReplyButKeepsHostMaintenance() async throws {
        let f = try await ComponentUpdateTests.Fixture()
        defer { f.dispose() }
        let initial = try await f.install("Aides-Project/comp-writing")
        let other = try await f.service.pair(code: f.service.host.createInvite(), name: "Remaining client")
        let workspace = try #require(await f.service.store.snapshot().workspaceID)
        let fresh = CJ.object(["action": .string("updates"), "workspaceID": .id(workspace), "fresh": .bool(true)])
        try await f.remote.publish("1.0.1")
        let before = await f.remote.requests.count
        await f.remote.interrupt {
            _ = try await f.service.revoke(f.device.id, deviceID: other.deviceID)
        }

        do {
            _ = try await f.gateway.manage(fresh, device: f.device.id, service: f.service, distribution: f.distribution)
            Issue.record("A revoked device received update results")
        } catch let error as Abort {
            #expect(error.status == .unauthorized)
        }

        let after = await f.service.store.snapshot()
        let replacement = try #require(after.installed?[initial.storageKey])
        #expect(replacement.manifest.version == "1.0.1")
        #expect(replacement.generation != initial.generation)
        #expect(after.app.devices.map(\.id) == [other.deviceID])
        #expect(try f.gateway.policy.componentMaintenance(in: after).device == nil)
        try f.gateway.registry.verifyContents(replacement)

        let cache = CJ.object(["action": .string("updates"), "workspaceID": .id(workspace), "cachedOnly": .bool(true)])
        await #expect(throws: Abort.self) {
            try await f.gateway.manage(cache, device: f.device.id, service: f.service, distribution: f.distribution)
        }
        let peer = try await f.gateway.manage(cache, device: other.deviceID, service: f.service, distribution: f.distribution)
        let rows = try #require(peer["updates"]?.list)
        #expect(rows.count == 1 && rows.first?["status"] == .string("installed"))
        #expect(rows.first?["installation"] == .string(initial.storageKey))
        let requests = await f.remote.requests.dropFirst(before)
        #expect(requests.filter { $0.hasSuffix(".zip") }.count == 1 && requests.count == 3)
    }
}
