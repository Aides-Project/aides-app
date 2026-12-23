#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct UninstallCleanupTests {
    @Test(arguments:[false,true])
    func eitherProtocolLeavesRetryableResidue(_ legacy: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let fixture = try await AccountFixture(root)
        let account = try await fixture.connect()
        let second = try await fixture.connect()
        let service = fixture.service
        let blocked = root.appending(path:"credentials/host-accounts").appending(path:account.generation.uuidString)
        try fixture.vault.remove(account.generation)
        try FileManager.default.createDirectory(at:blocked,withIntermediateDirectories:false)
        let gateway = OperationGateway(registry:ComponentRegistry(workspace:service.host.directory))
        let response: CJ
        if legacy {
            let receipt = try await service.store.update { state in
                let edit = ComponentEdit(state.contextRevision ?? 0,
                    .uninstall(fixture.installation.uuidString,[fixture.area.id,fixture.second.id]))
                return try gateway.applyComponentEdit(edit,device:fixture.remote.id,state:&state).1
            }
            response = try await service.finishUninstallCleanup(receipt)
        } else {
            response = try await fixture.manage("uninstall",["installation":.id(fixture.installation)],as:fixture.remote.id)
        }
        #expect(response["cleanupPending"] == .bool(true))
        #expect(response["results"]?.list.count == 2)
        #expect(response["results"]?.list.allSatisfy { $0["provider"] == .string("notRequested") } == true)
        #expect(throws:ComponentAdapterError.self) { try fixture.vault.read(second) }
        let reopened = try await AidesService(host:service.host)
        let state = await reopened.store.snapshot()
        #expect(state.installed?[fixture.installation.uuidString] == nil)
        #expect(state.components.connections.isEmpty && state.accounts.links.isEmpty)
        let outstanding = try #require(try state.retirementReceipts().first)
        #expect(outstanding.pending.map(\.generation) == [account.generation])
        #expect(outstanding.id == response["id"]?.uuid)
        try FileManager.default.removeItem(at:blocked)
        let retry: CJ = .object(["action":.string("accountCleanup"),"workspaceID":.id(account.workspace),
            "receipt":.id(outstanding.id),"revision":.int(state.contextRevision ?? 0)])
        let cleared = try await gateway.manage(retry,device:fixture.owner.id,service:reopened)
        #expect(cleared["cleanupPending"] == .bool(false))
        #expect(try await reopened.store.snapshot().retirementReceipts().first?.pending.isEmpty == true)
    }
}
#endif
