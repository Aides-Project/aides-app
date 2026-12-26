#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ServerCustodyTests {
    @Test(arguments:[true,false])
    func revokingEitherDesktopPreservesWorkspaceGrantsAndAudit(_ local: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let service = f.service
        let code = try await service.createInvite(deviceID:f.remote.id).code
        let third = try await service.pair(code:code,name:f.owner.name)
        let removed = local ? f.owner.id : f.remote.id
        let survivor = local ? f.remote.id : f.owner.id
        let grant = try await f.connect(as:removed)
        let (binding,page) = try await f.bind(grant,in:f.area)
        let other = try await f.connect(as:survivor)
        let prior = await service.store.snapshot()
        _ = try await service.revoke(removed,deviceID:third.deviceID)
        let state = await service.store.snapshot()
        #expect(!state.app.devices.contains(where: { $0.id == removed }))
        #expect(state.components.connections == prior.components.connections)
        #expect(state.accounts.links == prior.accounts.links)
        #expect(state.accounts.identities == prior.accounts.identities)
        #expect(state.components.settings[binding.id] == prior.components.settings[binding.id])
        #expect(try state.activeBinding(binding.id).generation == binding.generation)
        #expect(try state.activeBinding(page.id).version == page.version)
        #expect(try HostAccount.custodian(in:state) == grant.owner)
        #expect(grant.authorizedBy == removed && grant.owner == f.owner.id)
        #expect(try f.vault.read(grant).access == "synthetic-access")
        let query = ["workspaceID":CJ.id(grant.workspace),"connection":.id(grant.id)]
        for client in [survivor,third.deviceID] {
            let status = try await f.manage("accountStatus",query,as:client)
            #expect(status["status"] == .string("connected"))
        }
        await #expect(throws:(any Error).self) { try await f.manage("disconnect",query,as:removed) }
        if local {
            #expect(state.devices?.host == nil)
            let probe = ComponentDelivery(testHostHandler:{ request in
                let principal = try await request.account()
                #expect(request.target == nil && principal == grant)
                let secret = try await request.accountSecret(principal,requiring:["list"])
                #expect(secret == "synthetic-access")
                await #expect(throws:ComponentAdapterError.self) {
                    try await request.accountSecret(principal,requiring:["write"])
                }
                return .object(["ok":.bool(true)])
            })
            #expect(try await f.call(page,"list",using:probe)["data"]?["ok"] == .bool(true))
        }
        _ = try await f.manage("rotateAccount",query.merging([
            "secret":.string("new-synthetic"),"scopes":.array([.string("list")])]) { _,new in new },as:third.deviceID)
        let rotatedState = await service.store.snapshot()
        let rotated = try HostAccount.decode(#require(rotatedState.components.connections[grant.id]))
        #expect(rotated.scopes == ["list"] && rotated.authorizedBy == third.deviceID && rotated.owner == grant.owner)
        #expect(throws:ComponentAdapterError.self) { try f.vault.read(grant) }
        _ = try await f.manage("disconnect",query,as:survivor)
        #expect(throws:ComponentAdapterError.self) { try f.vault.read(rotated) }
        #expect(try f.vault.read(other).access == "synthetic-access")
        let reopened = try await AidesService(host:service.host)
        let saved = await reopened.store.snapshot()
        #expect(saved.components.connections[grant.id] == nil)
        #expect(saved.accountState(other.id) == .active)
        try other.validateOwner(in:saved)
    }

    @Test func serverOnlyRegistrationRequiresNoDesktopAndPreservesHTTPNamespace() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        _ = try await f.service.revoke(f.owner.id,deviceID:f.remote.id)
        let account = try await f.connect(as:f.remote.id)
        #expect(account.owner == account.workspace)
        let (_,page) = try await f.bind(account,in:f.area)
        let installation = try await HTTPAccountTests().install(f)
        let response = try await f.manage("connect",["installation":.id(installation),"entry":.string("web"),
            "origin":.string("https://example.org"),"name":.string("Demo"),"secret":.string("http-synthetic")],
            as:f.remote.id)
        let id = try response.identifier("connection")
        let replacement = PairedDevice(name:f.owner.name)
        try await f.service.store.update { state in
            state.app.devices.append(replacement)
            var profile = DeviceProfile(replacement.id,alias:"Host",enabled:false)
            profile.verifiedHost = true
            state.devices?.profiles.append(profile)
            state.devices?.host = replacement.id
        }
        let reopened = try await AidesService(host:f.service.host)
        let state = await reopened.store.snapshot()
        #expect(try HostAccount.custodian(in:state) == account.workspace)
        #expect(try f.vault.httpKey(for:id,in:state) == "http-synthetic")
        #expect(try await f.call(page,on:reopened)["data"]?["status"] == .string("connected"))
    }

    @Test func copiedVaultCannotAuthorizeEvenWithPairedHostAndUnmodifiedEnvelope() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root.appending(path:"original"))
        let account = try await f.connect()
        let (_,page) = try await f.bind(account,in:f.area)
        let copy = root.appending(path:"copy")
        try FileManager.default.copyItem(at:f.service.host.directory,to:copy)
        // Read-only inspection has no AidesService initializer. Its proof must
        // come from the opened database and may not be inherited by a copy.
        let original = try #require(try StateStore<ServerState>.readExisting(directory:f.service.host.directory))
        let copied = try #require(try StateStore<ServerState>.readExisting(directory:copy))
        #expect(original.accountState(account.id) == .active)
        #expect(copied.accountState(account.id) == .reauthorizationRequired)
        #expect(throws:ComponentAdapterError.self) { try copied.connectionLease(account.id) }
        let server = try await AidesService(host:Host(environment:["AIDES_DATA_DIR":copy.path]))
        let state = await server.store.snapshot()
        #expect(state.workspaceID == account.workspace && state.devices?.host == f.owner.id)
        #expect(state.accountState(account.id) == .reauthorizationRequired)
        #expect(throws:ComponentAdapterError.self) { try account.validateOwner(in:state) }
        #expect(throws:ComponentAdapterError.self) { try state.connectionEpoch(account.id) }
        await #expect(throws:(any Error).self) { try await f.call(page,on:server) }
        let gateway = OperationGateway(registry:ComponentRegistry(workspace:server.host.directory))
        let answer = try await gateway.manage(.object(["action":.string("accounts"),
            "workspaceID":.id(account.workspace)]),device:f.remote.id,service:server)
        let data = try JSONEncoder().encode(answer)
        let result = try JSONDecoder().decode(WorkspaceAccountDirectory.self,from:data)
        let summary = try #require(result.accounts.first?.connections.first)
        #expect(summary.custodyUnavailable == true && summary.credentialIssue == .credentialUnavailable)
        #expect(!summary.canReauthorize)
        #expect(data.range(of:Data("synthetic-access".utf8)) == nil)
        #expect(try await f.call(page)["data"]?["status"] == .string("connected"))
    }

    @Test(arguments:[true,false])
    func prePinWorkspaceRequiresVerifiedOriginalHostAndRollsBackFailedRevocation(_ verified: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let account = try await f.connect()
        try await f.service.store.update { state in
            state.accounts.custody = nil
            state.devices?.profiles[0].verifiedHost = verified
        }
        let upgraded = try await AidesService(host:f.service.host)
        let store = upgraded.store
        let before = await store.snapshot()
        #expect(((try? before.connectionLease(account.id)) != nil) == verified)
        try await store.auxiliary { _,tx in
            try tx.write("CREATE TRIGGER fail_revoke BEFORE UPDATE ON state BEGIN SELECT RAISE(ABORT,'test'); END")
        }
        await #expect(throws:StorageError.self) {
            try await upgraded.revoke(f.owner.id,deviceID:f.remote.id)
        }
        let rollback = await store.snapshot()
        #expect(rollback.accounts == before.accounts && rollback.app.devices.map(\.id) == before.app.devices.map(\.id))
        #expect(try f.vault.read(account).access == "synthetic-access")
        try await store.auxiliary { _,tx in try tx.write("DROP TRIGGER fail_revoke") }
        _ = try await upgraded.revoke(f.owner.id,deviceID:f.remote.id)
        let reopened = try await AidesService(host:f.service.host)
        let after = await reopened.store.snapshot()
        #expect(after.components.connections[account.id] == before.components.connections[account.id])
        #expect(try f.vault.read(account).access == "synthetic-access")
        #expect(after.accountState(account.id) == (verified ? .active : .reauthorizationRequired))
    }
}
#endif
