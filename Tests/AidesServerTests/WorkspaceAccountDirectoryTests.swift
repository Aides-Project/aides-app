#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct WorkspaceAccountDirectoryTests {
    @Test func pairedProjectionIsScopedAndExcludesPrivateIdentityAndResourceFields() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let first = try await f.connect(as:f.remote.id)
        let second = try await f.connect()
        let (source,_) = try await f.bind(first,in:f.area)
        _ = try await f.bind(first,in:f.second)
        let workspace = first.workspace
        let fields = ["workspaceID":CJ.id(workspace)]
        let initial = await f.service.store.snapshot()
        let account = try #require(initial.accounts.links[first.id]?.account)
        #expect(initial.accounts.links[second.id]?.account != account)
        #expect(initial.accounts.identities.count == 2)
        let caps = try await f.manage("revision",[:],as:f.remote.id)
        #expect(caps["accountDirectory"]?.intValue == 1 && caps["workspaceAccounts"] == .bool(true))
        let firstReply = try await f.manage("accounts",fields,as:f.remote.id)
        let data = try JSONEncoder().encode(firstReply)
        let result = try JSONDecoder().decode(WorkspaceAccountDirectory.self,from:data)
        #expect(result.workspaceID == workspace && result.revision == initial.contextRevision)
        let row = try #require(result.accounts.first { $0.id == account }?.connections.first)
        #expect(row.id == first.id && row.owner == f.owner.id && row.status == .active)
        #expect(Set(row.bindings.map(\.area)) == [f.area.id,f.second.id])
        #expect(row.bindings.allSatisfy { Set($0.operations) == ["status","list","refresh"] })
        #expect(Set(row.scopes) == first.scopes)
        #expect(!row.canReauthorize && !row.pendingRecovery)
        for invalid in [[:], ["workspaceID":CJ.id(UUID())], ["workspaceID":.id(workspace),"proof":.string("forged")]] {
            await #expect(throws:(any Error).self) { try await f.manage("accounts",invalid,as:f.remote.id) }
        }
        await #expect(throws:(any Error).self) { try await f.manage("accounts",fields,as:UUID()) }
        let grant = UUID()
        try await f.service.store.update { state in
            state.accounts.identities[account]?.proof = .string("private-proof")
            state.accounts.identities[account]?.paused = true
            state.accounts.identities[account]?.category = .education
            var values = state.components.settings[source.id]?.objectValue ?? [:]
            values["apple"] = .object(["profile":.string("apple.calendar"),"device":.id(f.owner.id),
                "label":.string("Events"),"actions":.array([.string("list")]),
                "grant":.id(grant),"resource":.string("private-root")])
            state.components.settings[source.id] = .object(values)
        }
        let paused = try await f.manage("accounts",fields,as:f.remote.id)
        let pausedData = try JSONEncoder().encode(paused)
        let response = try JSONDecoder().decode(WorkspaceAccountDirectory.self,from:pausedData)
        let owner = try #require(response.accounts.first { $0.id == account })
        #expect(owner.category == .education && owner.paused)
        #expect(owner.connections.first?.status == .paused && owner.connections.first?.paused == false)
        #expect(paused["appleSources"]?.list.first?["id"]?.uuid == source.id)
        for value in ["private-proof","private-root",grant.uuidString,first.subject,first.generation.uuidString,
                      "synthetic-access",f.remote.id.uuidString,"authorizedBy","endpoint"] {
            #expect(pausedData.range(of:Data(value.utf8)) == nil)
        }
        let unrelated = try #require(response.accounts.first { $0.id != account })
        #expect(!unrelated.paused && unrelated.connections.first?.status == .active)
        let snapshot = await f.service.store.snapshot()
        #expect(snapshot.components.connections == initial.components.connections)
        #expect(snapshot.accounts.links == initial.accounts.links)
        _ = try await f.service.revoke(f.remote.id)
        await #expect(throws:(any Error).self) { try await f.manage("accounts",fields,as:f.remote.id) }
    }

    @Test func recoveredRowsRemainVisibleWithoutRestoringActiveCredentials() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let first = try await f.connect()
        let second = try await f.connect()
        try await f.service.store.update { state in
            let account = try #require(state.accounts.links[first.id]?.account)
            #expect(throws:ComponentAdapterError.self) { try state.linkAccount(second.id,to:account) }
            let row = try #require(state.components.connections[first.id])
            state.accounts.links[first.id]?.recovery = .object(["row":row])
            state.accounts.links[first.id]?.status = .disconnected
            state.components.connections[first.id] = nil
        }
        let data = try await f.manage("accounts",["workspaceID":.id(first.workspace)])
        let all = try JSONDecoder().decode(WorkspaceAccountDirectory.self,from:JSONEncoder().encode(data))
        let summaries = all.accounts.flatMap(\.connections)
        #expect(summaries.first { $0.id == first.id }?.status == .disconnected)
        #expect(summaries.first { $0.id == second.id }?.status == .active)
        let reopened = try #require(try StateStore<ServerState>.readExisting(directory:root))
        #expect(reopened.components.connections[first.id] == nil)
        #expect(reopened.accountState(first.id) == .disconnected)
        #expect(reopened.accountState(second.id) == .active)
        #expect(reopened.containsUserData(ignoringLocalDevice:f.owner.id))
    }

    /// Exercise actual old registration, vault, paired read, and rotation
    /// routes. The frozen wire tests separately pin the schema-3 structure.
    @Test(arguments:[false,true])
    func legacyClientsKeepOriginalCustodyAndOnlyRotateWithinTheirGrant(_ paired: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let account = try await f.connect(as:paired ? f.remote.id : f.owner.id)
        let other = try await f.connect()
        let (source,page) = try await f.bind(account,in:f.area)
        var snapshot = await f.service.store.snapshot()
        let secret = try f.vault.read(account)
        if !paired {
            var fields = try #require(snapshot.components.connections[account.id]?.objectValue)
            fields["authorizedBy"] = nil
            let original = try HostAccount.decode(.object(fields))
            try f.vault.remove(account.generation)
            try f.vault.stage(secret,for:original)
            snapshot.components.connections[account.id] = .object(fields)
        }
        let payload = try snapshot.workspaceSnapshot()
        var rootFields = try #require(try JSONSerialization.jsonObject(with:payload) as? [String:Any])
        rootFields["schemaVersion"] = 3
        rootFields["accounts"] = nil
        // A schema-3 writer could not have committed the later permissions
        // migration. Keep rejecting a relabeled modern snapshot.
        let mixed = try JSONSerialization.data(withJSONObject:rootFields)
        #expect(throws:StorageError.self) { _ = try ServerState.migrate(mixed,rows:[:]) }
        var components = try #require(rootFields["components"] as? [String:Any])
        components["pauseMigrationVersion"] = nil
        rootFields["components"] = components
        let old = try JSONSerialization.data(withJSONObject:rootFields)
        try await f.service.store.auxiliary { _,tx in try tx.write("UPDATE state SET payload=? WHERE id=1",[.blob(old)]) }
        let service = try await AidesService(host:f.service.host)
        let migrated = await service.store.snapshot()
        #expect(migrated.schemaVersion == ServerState.componentSchema && migrated.components.pauseMigrationVersion == 1)
        #expect(migrated.componentMembership == snapshot.componentMembership)
        let identity = try #require(migrated.accounts.links[account.id]?.account)
        #expect(migrated.components.connections == snapshot.components.connections)
        #expect(migrated.components.settings == snapshot.components.settings)
        #expect(try CJ.encoding(migrated.bindings) == CJ.encoding(snapshot.bindings))
        let grant = try HostAccount.decode(#require(migrated.components.connections[account.id]))
        #expect(try f.vault.read(grant).version == secret.version)
        #expect(try await f.call(page,on:service)["data"]?["status"] == .string("connected"))
        let gateway = OperationGateway(registry:ComponentRegistry(workspace:root))
        let revision = try #require(migrated.contextRevision)
        func rotate(_ scopes: [String]) async throws -> CJ {
            try await gateway.manage(.object(["action":.string("rotateAccount"),"connection":.id(account.id),
                "revision":.int(revision),"hostCapabilities":HostCapability.advertisement,
                "secret":.string("replacement"),"scopes":.array(scopes.map(CJ.string))]),
                device:f.remote.id,service:service)
        }
        await #expect(throws:(any Error).self) { try await rotate(["list","extra"]) }
        #expect(try f.vault.read(grant).version == secret.version)
        #expect(try await rotate(["list"])["connection"] == .id(account.id))
        let updated = await service.store.snapshot()
        let current = try HostAccount.decode(#require(updated.components.connections[account.id]))
        #expect(current.generation != account.generation && current.scopes == ["list"])
        #expect(updated.accounts.links[account.id]?.account == identity)
        #expect(updated.components.connections[other.id] == migrated.components.connections[other.id])
        #expect(updated.bindings?.first { $0.id == source.id }?.enabled == false)
        #expect(throws:ComponentAdapterError.self) { try f.vault.read(grant) }
        await #expect(throws:(any Error).self) { try await f.call(page,on:service) }
    }
}
#endif
