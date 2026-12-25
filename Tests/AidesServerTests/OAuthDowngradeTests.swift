#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct OAuthDowngradeTests {
    @Test(arguments:["endpoint","entry","declaration"])
    func retiredAuthorityBlocksAlreadyBoundAccountsAfterReopen(_ collision: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let signer = OAuthDeliveryTests.Signer()
        let id = ["entry":"source","declaration":"main"][collision] ?? "demo"
        let address = collision == "endpoint" ? "https://API.EXAMPLE.COM.:443/list" : "https://other.example.org/list"
        let old = try await f.connect(["endpoint":.string(address)])
        let (binding,page) = try await f.bind(old,in:f.area)
        #expect(try await f.call(page)["data"]?["status"] == .string("connected"))
        let before = await f.service.store.snapshot()
        let fields: [String:CJ] = ["id":.string(id),"entry":.string(id),
            "declaration":.string(id),"callbackPath":.string("/oauth/" + id)]
        let active = try signer.document(1,fields:fields)
        let withdrawal = try signer.document(2,fields:fields.merging([
            "status":.string("withdrawn"),"origin":.string("https://new.example.com")
        ]) { _,new in new })
        for bytes in [active,withdrawal] {
            try await f.service.store.acceptOAuthSnapshot(bytes,keys:signer.keys,workspace:old.workspace)
        }
        try await OAuthDelivery.$testKeys.withValue(signer.keys) {
            let reopened = try await AidesService(host:f.service.host)
            let state = await reopened.store.snapshot()
            #expect(state.oauthProfileStatus == "available" && state.oauthProfiles.isEmpty)
            #expect(state.components.connections[old.id] == before.components.connections[old.id])
            #expect(try CJ.encoding(state.bindings) == CJ.encoding(before.bindings))
            let gateway = OperationGateway(registry:ComponentRegistry(workspace:reopened.host.directory))
            func manage(_ action: String, _ extra: [String:CJ] = [:]) async throws -> CJ {
                let current = await reopened.store.snapshot()
                let request: [String:CJ] = ["workspaceID":.id(old.workspace),"connection":.id(old.id),
                    "action":.string(action),"hostCapabilities":HostCapability.advertisement,
                    "revision":.int(current.contextRevision ?? 0)]
                return try await gateway.manage(.object(request.merging(extra) { _,value in value }),
                    device:f.remote.id,service:reopened)
            }
            await #expect(throws:StorageError.self) {
                try await reopened.store.acceptOAuthSnapshot(active,keys:signer.keys,workspace:old.workspace)
            }
            let status = try await manage("accountStatus")
            #expect(status == .object(["status":.string("unavailable"),"canRotate":.bool(false)]))
            await #expect(throws:ComponentAdapterError.denied) {
                try await manage("rotateAccount",["scopes":.array([.string("list")]),"secret":.string("new")])
            }
            await #expect(throws:ComponentAdapterError.denied) { try await f.call(page,on:reopened) }
            #expect(try f.vault.read(old).oauth == nil)
            _ = try await manage("disconnect")
            let retired = await reopened.store.snapshot()
            #expect(retired.components.connections[old.id] == nil)
            #expect(retired.bindings?.first { $0.id == binding.id }?.enabled == false)
            #expect(throws:ComponentAdapterError.self) { try f.vault.read(old) }
        }
    }

    @Test func preCallbackHostCannotAuthorizeAStandardServiceWithoutReviewedIdentity() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let signer = OAuthDeliveryTests.Signer()
        let package = try await OAuthChannelTests.install(signer,service:f.service,device:f.owner.id)
        let state = await f.service.store.snapshot()
        let workspace = try #require(state.workspaceID)
        let installation = try #require(package.installation)
        #expect(OAuthProvider.standardProfile(installation:installation,entry:"demo",in:state) != nil)
        // 0.8 sent no callback port and no profile identity. The verified
        // host still has its legacy built-in callback, but not for this service.
        let oldRequest: [String:CJ] = ["workspaceID":.id(workspace),"installation":.id(installation),
            "entry":.string("demo"),"declaration":.string("demo"),"origin":.string("https://api.example.com"),
            "method":.string("oauth"),"subject":.string("oauth"),"name":.string("Legacy"),
            "scopes":.array([.string("read")])]
        await #expect(throws:ComponentAdapterError.conflict) { try await f.manage("oauthBegin",oldRequest) }
        await #expect(throws:ComponentAdapterError.denied) {
            try await f.manage("oauthBegin",oldRequest,as:f.remote.id)
        }
        let latest = await f.service.store.snapshot()
        #expect(latest.components.connections.isEmpty && latest.contextRevision == state.contextRevision)
    }

    @Test func legacySignedPackageAndDiscoverySurviveServiceWithdrawal() async throws {
        let f = try await ComponentUpdateTests.Fixture()
        defer { f.dispose() }
        let original = try await f.install("Aides-Project/comp-writing")
        try await f.join(original)
        try await f.perform("bind",["binding":.object(["area":.id(f.area.id),"kind":.string("skill"),
            "entry":.string("example"),"installation":.string(original.storageKey)])])
        let state = await f.service.store.snapshot()
        let workspace = try #require(state.workspaceID)
        let request = CJ.object(["action":.string("oauthProfiles"),"workspaceID":.id(workspace)])
        func legacyDiscovery(_ service: AidesService) async throws -> [CJ] {
            let result = try await f.gateway.manage(request,device:f.device.id,service:service)
            return try #require(result["profiles"]?.arrayValue)
        }
        let baseline = try await legacyDiscovery(f.service)
        // Fastmail's installed renewal adapter cannot advertise a fresh
        // login until the public registration review is complete.
        #expect(baseline.isEmpty)
        let signer = OAuthDeliveryTests.Signer()
        for bytes in try [signer.document(1),signer.document(2,fields:["status":.string("withdrawn")])] {
            try await f.service.store.acceptOAuthSnapshot(bytes,keys:signer.keys,workspace:workspace)
            #expect(try await legacyDiscovery(f.service) == baseline)
        }
        try await OAuthDelivery.$testKeys.withValue(signer.keys) {
            let reopened = try await AidesService(host:f.service.host)
            let current = await reopened.store.snapshot()
            #expect(try await legacyDiscovery(reopened) == baseline)
            #expect(current.componentMembership == state.componentMembership)
            #expect(try CJ.encoding(current.bindings) == CJ.encoding(state.bindings))
            #expect(current.installed?[original.storageKey]?.generation == original.generation)
            #expect(current.contextRevision == state.contextRevision)
            try f.gateway.registry.verifyContents(original)
            #expect(await f.remote.requests.contains(ComponentDistribution.oauthURL) == false)
        }
    }
}
#endif
