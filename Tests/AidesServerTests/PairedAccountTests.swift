#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct PairedAccountTests {
    @Test func disconnectAndRotationAreBoundToLivePairingsAndWorkspace() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let other = PairedDevice(name:"Another client")
        try await f.service.store.update { $0.app.devices.append(other) }
        let account = try await f.connect(as:f.remote.id)
        _ = try await f.service.revoke(f.remote.id)
        let query: [String:CJ] = ["connection":.id(account.id),"workspaceID":.id(account.workspace)]
        let rotation = query.merging(["secret":CJ.string("replacement"),"scopes":.array([.string("list")])]) { _,new in new }
        await #expect(throws:(any Error).self) { try await f.manage("disconnect",query,as:f.remote.id) }
        await #expect(throws:(any Error).self) { try await f.manage("rotateAccount",rotation,as:f.remote.id) }
        for (action,payload) in [("disconnect",query),("rotateAccount",rotation)] {
            var stale = payload
            stale["workspaceID"] = .id(UUID())
            await #expect(throws:(any Error).self) { try await f.manage(action,stale,as:other.id) }
        }
        #expect(try f.vault.read(account).access == "synthetic-access")
        _ = try await f.manage("rotateAccount",rotation,as:other.id)
        let state = await f.service.store.snapshot()
        let rotated = try HostAccount.decode(#require(state.components.connections[account.id]))
        #expect(rotated.owner == f.owner.id && rotated.authorizedBy == other.id)
        #expect(try f.vault.read(rotated).access == "replacement")
        #expect(throws:ComponentAdapterError.self) { try f.vault.read(account) }
        _ = try await f.manage("disconnect",query)
        #expect(throws:ComponentAdapterError.self) { try f.vault.read(rotated) }
    }

    @Test func simultaneousEditorsCannotReviveAnOldGrant() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let account = try await f.connect(as:f.remote.id)
        let gateway = OperationGateway(registry:ComponentRegistry(workspace:f.service.host.directory))
        let revision = try #require(await f.service.store.snapshot().contextRevision)
        let winners = await withTaskGroup(of:Bool.self) { group in
            for i in 0..<12 {
                group.addTask {
                    var fields:[String:CJ] = ["connection":.id(account.id),"workspaceID":.id(account.workspace),
                        "action":.string("disconnect"),"revision":.int(revision),"hostCapabilities":HostCapability.advertisement]
                    if i.isMultiple(of:2) {
                        fields["action"] = .string("rotateAccount")
                        fields["secret"] = .string("replacement-\(i)")
                        fields["scopes"] = .array([.string("list")])
                    }
                    let editor = i.isMultiple(of:2) ? f.remote.id : f.owner.id
                    return (try? await gateway.manage(.object(fields),device:editor,service:f.service)) != nil
                }
            }
            var count = 0
            for await success in group where success { count += 1 }
            return count
        }
        #expect(winners == 1)
        #expect(throws:ComponentAdapterError.self) { try f.vault.read(account) }
        let state = await f.service.store.snapshot()
        #expect(state.contextRevision == revision + 1)
        if let live = state.components.connections[account.id] {
            let replacement = try HostAccount.decode(live)
            #expect(try f.vault.read(replacement).access.hasPrefix("replacement-"))
            _ = try await f.manage("disconnect",["connection":.id(account.id)])
        }
        let files = try FileManager.default.contentsOfDirectory(atPath:root.appending(path:"credentials/host-accounts").path)
        #expect(files.isEmpty)
    }

    @Test func hostMustStillBeVerifiedEvenWhenCallerIsPaired() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let original = try await f.connect()
        try await f.service.store.update { $0.devices?.profiles[0].verifiedHost = false }
        await #expect(throws:ComponentAdapterError.denied) { try await f.connect(as:f.remote.id) }
        await #expect(throws:ComponentAdapterError.denied) {
            try await f.manage("rotateAccount",["connection":.id(original.id),"secret":.string("replacement"),
                "scopes":.array([.string("list")])],as:f.remote.id)
        }
        #expect(try f.vault.read(original).access == "synthetic-access")
        // The workspace must still be able to disconnect an unusable credential.
        _ = try await f.manage("disconnect",["connection":.id(original.id)],as:f.remote.id)
        #expect(throws:ComponentAdapterError.self) { try f.vault.read(original) }
    }
}
#endif
