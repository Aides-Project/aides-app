#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct AccountRetirementTests {
    private func fixture(_ run: (AccountFixture) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        try await run(AccountFixture(root))
    }

    @Test func groupedIdentityKeepsItsSiblingAndNeverRestoresRetiredGrants() async throws {
        try await fixture { f in
            let account = try await f.connect()
            let second = try await f.connect()
            let personal = try await f.connect(["subject":.string("different")])
            let (first,page) = try await f.bind(account, in:f.area)
            let (other,_) = try await f.bind(account, in:f.second)
            let (_,siblingPage) = try await f.bind(second, in:f.area)
            _ = try await f.manage("automate", ["binding":.id(first.id), "name":.string("Sync"),
                "operation":.string("refresh"), "network":.bool(true), "budget":.int(10),
                "trigger":.string("schedule"), "schedule":.string("14:00"),
                "input":.object([:]), "timeZone":.string("UTC")])
            let identity = try await f.service.store.update { state in
                let id = try #require(state.accounts.links[account.id]?.account)
                // Synthetic grouping only. Production uses provider-verified subjects.
                state.accounts.links[second.id]?.account = id
                return id
            }
            let dispatch = UUID()
            try await f.service.store.update {
                $0.components.receipts[dispatch] = .object(["binding":.id(first.id), "page":.id(page.id),
                    "status":.string("dispatching"), "payload":.string("sensitive")])
            }
            let scope: [String:CJ] = ["account":.id(identity), "workspaceID":.id(account.workspace)]
            var request = scope
            request["connections"] = .array([.id(account.id)])
            request["remove"] = .bool(false)
            let preview = try await f.manage("accountImpact", request, as:f.remote.id)
            #expect(preview["connections"] == .int(1))
            #expect(preview["manual"] == .int(1))
            #expect(preview["areas"] == .array([.string("Area"),.string("Second")]))
            #expect(preview["components"] == .array([.string("Demo")]))
            #expect(preview["plans"] == .int(1) && preview["bindings"] == .int(2))
            #expect(preview["revision"] == nil)
            request["remove"] = nil
            request["preview"] = preview["preview"]
            let confirmation = request
            await #expect(throws:(any Error).self) { try await f.manage("accountRemove", confirmation, as:f.remote.id) }
            await #expect(throws:(any Error).self) { try await f.manage("accountDisconnect", confirmation) }
            let result = try await f.manage("accountDisconnect", confirmation, as:f.remote.id)
            #expect(result["local"] == .string("disconnected"))
            #expect(result["results"]?.list.first?["provider"] == .string("manual"))
            #expect(result["cleanupPending"] == .bool(false))
            let state = await f.service.store.snapshot()
            #expect(state.accountState(account.id) == .disconnected)
            #expect(state.context.connectionHandoffFloors[account.id] != nil)
            #expect(state.context.connectionHandoffFloors[second.id] == nil)
            #expect(state.recoveryBindings(account.id) == [first.id,other.id])
            #expect(state.components.receipts[dispatch]?["status"] == .string("unknown"))
            #expect(state.components.receipts[dispatch]?["payload"] == nil)
            #expect(state.bindings?.first { $0.id == page.id }?.version == page.version + 1)
            #expect(state.components.connections[account.id] == nil)
            #expect(state.bindings?.first { $0.id == first.id }?.enabled == false)
            #expect(state.components.rules.values.first?["status"] == .string("revoked"))
            #expect(throws:ComponentAdapterError.self) { try f.vault.read(account) }
            await #expect(throws:(any Error).self) { try await f.call(page) }
            #expect(try await f.call(siblingPage)["data"]?["status"] == .string("connected"))
            var whole = scope
            whole["remove"] = .bool(true)
            let impact = try await f.manage("accountImpact", whole)
            #expect(impact["connections"] == .int(2) && impact["manual"] == .int(1))
            #expect(impact["bindings"] == .int(3))
            whole["remove"] = nil
            whole["preview"] = impact["preview"]
            let removed = try await f.manage("accountRemove", whole)
            #expect(removed["local"] == .string("removed"))
            #expect(removed["results"]?.list.count == 2)
            #expect(removed["results"]?.list.contains { $0["provider"] == .string("notRequested") } == true)
            let latest = await f.service.store.snapshot()
            #expect(latest.accounts.identities[identity] == nil)
            #expect(latest.accounts.links[account.id] == nil && latest.accounts.links[second.id] == nil)
            #expect(latest.components.settings[first.id] == nil && latest.components.rules.isEmpty)
            #expect(latest.accountState(personal.id) == .active)
            #expect(try f.vault.read(personal).access == "synthetic-access")
            #expect(throws:ComponentAdapterError.self) { try f.vault.read(second) }
            await #expect(throws:(any Error).self) { try await f.bind(account, in:f.area) }
            await #expect(throws:(any Error).self) {
                try await f.manage("rotateAccount", ["connection":.id(account.id), "secret":.string("late"),
                                                      "scopes":.array([.string("list")])])
            }
            let restarted = try await AidesService(host:f.service.host)
            let reopened = await restarted.store.snapshot()
            #expect(reopened.accounts.identities[identity] == nil)
            #expect(reopened.accounts.links[account.id] == nil && reopened.accounts.links[second.id] == nil)
            #expect(try reopened.retirementReceipts().count == 2)
        }
    }

    @Test(arguments:[false,true])
    func retiringAnAccountCancelsItsOutstandingRead(_ removing: Bool) async throws {
        try await fixture { f in
            let account = try await f.connect()
            let (_,page) = try await f.bind(account, in:f.area)
            let identity = try #require(await f.service.store.snapshot().accounts.links[account.id]?.account)
            let (events, signal) = AsyncStream.makeStream(of:Bool.self)
            let timeout = Task { try await Task.sleep(for:.seconds(6)); signal.finish() }
            let delivery = ComponentDelivery(testHostHandler: { request in
                _ = try await request.account()
                signal.yield(true)
                do { try await Task.sleep(for:.seconds(4)) }
                catch { signal.yield(false); throw error }
                Issue.record("A retired request was left running")
                return .object(["ok":.bool(true)])
            })
            let operation = Task { try await f.call(page, "list", using:delivery) }
            defer { signal.finish(); timeout.cancel(); operation.cancel() }
            var iterator = events.makeAsyncIterator()
            try #require(await iterator.next() == true)
            let review = try await f.manage("accountImpact", ["workspaceID":.id(account.workspace),
                "account":.id(identity), "remove":.bool(removing)])
            _ = try await f.manage(removing ? "accountRemove" : "accountDisconnect", ["workspaceID":.id(account.workspace),
                "account":.id(identity), "preview":try #require(review["preview"])])
            #expect(await iterator.next() == false)
            await #expect(throws:(any Error).self) { try await operation.value }
        }
    }

    @Test func concurrentChangesInvalidateEvenAnUnchangedCount() async throws {
        try await fixture { f in
            let account = try await f.connect()
            let (source,_) = try await f.bind(account, in:f.area)
            let state = await f.service.store.snapshot()
            let identity = try #require(state.accounts.links[account.id]?.account)
            let ticket = UUID()
            try await f.service.store.update {
                $0.components.receipts[ticket] = .object(["status":.string("waiting"), "binding":.id(source.id),
                                                         "payload":.string("before")])
            }
            let query: [String:CJ] = ["workspaceID":.id(account.workspace), "account":.id(identity), "remove":.bool(true)]
            let preview = try await f.manage("accountImpact", query)
            #expect(preview["reviews"] == .int(1))
            try await f.service.store.update {
                $0.components.receipts[ticket] = .object(["status":.string("waiting"), "binding":.id(source.id),
                                                         "payload":.string("after")])
            }
            let fields: [String:CJ] = ["workspaceID":.id(account.workspace), "account":.id(identity),
                                       "preview":try #require(preview["preview"])]
            await #expect(throws:ComponentAdapterError.conflict) { try await f.manage("accountRemove", fields) }
            #expect(try f.vault.read(account).access == "synthetic-access")
            #expect(await f.service.store.snapshot().accountRetirements?.isEmpty != false)
        }
    }

    @Test func anOldPreviewCannotTargetAnotherWorkspaceAccountOrGeneration() async throws {
        try await fixture { f in
            let first = try await f.connect()
            let second = try await f.connect()
            let state = await f.service.store.snapshot()
            let identity = try #require(state.accounts.links[first.id]?.account)
            let query: [String:CJ] = ["workspaceID":.id(first.workspace), "account":.id(identity), "remove":.bool(true)]
            let mixed = query.merging(["connections":CJ.array([.id(first.id),.id(second.id)])]) { _,new in new }
            await #expect(throws:(any Error).self) { try await f.manage("accountImpact", mixed, as:f.remote.id) }
            let impact = try await f.manage("accountImpact", query, as:f.remote.id)
            let preview = try #require(impact["preview"])
            let fields: [String:CJ] = ["workspaceID":.id(first.workspace), "account":.id(identity), "preview":preview]
            let foreign = fields.merging(["workspaceID":CJ.id(UUID())]) { _,new in new }
            await #expect(throws:(any Error).self) { try await f.manage("accountRemove", foreign, as:f.remote.id) }
            _ = try await f.manage("rotateAccount", ["connection":.id(first.id), "secret":.string("renewed"),
                                                     "scopes":.array([.string("list")])])
            await #expect(throws:(any Error).self) { try await f.manage("accountRemove", fields, as:f.remote.id) }
            let latest = await f.service.store.snapshot()
            let renewed = try HostAccount.decode(#require(latest.components.connections[first.id]))
            #expect(try f.vault.read(renewed).access == "renewed")
            #expect(try f.vault.read(second).access == "synthetic-access")
            let newImpact = try await f.manage("accountImpact", query, as:f.remote.id)
            _ = try await f.service.revoke(f.remote.id)
            let stale = fields.merging(["preview":try #require(newImpact["preview"])]) { _,new in new }
            await #expect(throws:(any Error).self) { try await f.manage("accountRemove", stale, as:f.remote.id) }
            await #expect(throws:(any Error).self) {
                try await f.manage("accountReceipts", ["workspaceID":.id(first.workspace)], as:f.remote.id)
            }
            #expect(try f.vault.read(renewed).access == "renewed")
        }
    }

    @Test func restartFinishesAnInterruptedUnlink() async throws {
        try await fixture { f in
            let account = try await f.connect()
            let state = await f.service.store.snapshot()
            let identity = try #require(state.accounts.links[account.id]?.account)
            let scope = try RetirementScope(.object(["workspaceID":.id(account.workspace), "account":.id(identity),
                "action":.string("accountImpact"), "revision":.int(state.contextRevision ?? 0), "remove":.bool(true)]),
                device:f.owner.id)
            let id = UUID()
            // Simulate termination after the local transaction and before file deletion.
            try await f.service.store.update { state in
                let plan = try AccountRetirement(scope, in:state)
                _ = try state.commitRetirement(plan, scope:scope, id:id, vault:f.vault)
            }
            #expect(try f.vault.read(account).access == "synthetic-access")
            let reopened = try await AidesService(host:f.service.host)
            let current = await reopened.store.snapshot()
            #expect(try current.retirementReceipts().first?.pending.isEmpty == true)
            #expect(current.accounts.links[account.id] == nil && current.components.connections[account.id] == nil)
            #expect(throws:ComponentAdapterError.self) { try f.vault.read(account) }
        }
    }

    @Test(arguments:["permissions","directory"])
    func localCleanupCanBeRetriedByAnotherDeviceAfterRestart(_ issue: String) async throws {
        try await fixture { f in
            let original = try await f.connect()
            let state = await f.service.store.snapshot()
            let workspace = original.workspace
            let identity = try #require(state.accounts.links[original.id]?.account)
            let query: [String:CJ] = ["workspaceID":.id(workspace), "account":.id(identity), "remove":.bool(true)]
            let impact = try await f.manage("accountImpact", query, as:f.remote.id)
            let id = try impact.identifier("preview")
            let path = f.service.host.directory.appending(path:"credentials/host-accounts").path
            let generation = path + "/" + original.generation.uuidString
            if issue == "permissions" {
                try FileManager.default.setAttributes([.posixPermissions:0o755], ofItemAtPath:path)
            } else {
                try f.vault.remove(original.generation)
                try FileManager.default.createDirectory(atPath:generation, withIntermediateDirectories:false)
            }
            let command = CJ.object(["action":.string("accountRemove"), "revision":.int(state.contextRevision ?? 0),
                                     "account":.id(identity), "workspaceID":.id(workspace), "preview":.id(id)])
            let gateway = OperationGateway(registry:ComponentRegistry(workspace:f.service.host.directory))
            let reply = try await gateway.manage(command, device:f.remote.id, service:f.service)
            #expect(reply["cleanupPending"] == .bool(true))
            #expect(await f.service.store.snapshot().components.connections[original.id] == nil)
            #expect(FileManager.default.fileExists(atPath:path + "/" + original.generation.uuidString))
            let reopened = try await AidesService(host:f.service.host)
            let replay = try await gateway.manage(command, device:f.remote.id, service:reopened)
            #expect(replay == reply)
            let receipts = try await gateway.manage(.object(["action":.string("accountReceipts"),"workspaceID":.id(workspace)]),
                                                   device:f.owner.id, service:reopened)
            #expect(receipts["receipts"] == .array([reply]))
            if issue == "permissions" {
                try FileManager.default.setAttributes([.posixPermissions:0o700], ofItemAtPath:path)
            } else {
                #expect(FileManager.default.fileExists(atPath:generation))
                try FileManager.default.removeItem(atPath:generation)
            }
            let retry = CJ.object(["action":.string("accountCleanup"), "workspaceID":.id(workspace), "receipt":.id(id),
                                   "revision":.int(await reopened.store.snapshot().contextRevision ?? 0)])
            let done = try await gateway.manage(retry, device:f.owner.id, service:reopened)
            #expect(done["cleanupPending"] == .bool(false))
            #expect(try await gateway.manage(retry, device:f.remote.id, service:reopened) == done)
            #expect(!FileManager.default.fileExists(atPath:path + "/" + original.generation.uuidString))
            #expect(try await reopened.store.snapshot().retirementReceipts().count == 1)
        }
    }
}
#endif
