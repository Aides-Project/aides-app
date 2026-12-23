#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct StandardAccountGateTests {
    @Test func unsignedReferenceCannotUseAnyRegistrationFallback() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let fixtures = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"Fixtures/OAuthService")
        var manifest = try #require(JSONDecoder().decode(CJ.self,from:Data(
            contentsOf:fixtures.appending(path:"component.json"))).objectValue)
        manifest["id"] = .string("fork")
        let manifestData = try JSONEncoder().encode(CJ.object(manifest))
        let connector = try Data(contentsOf:fixtures.appending(path:"connector.json"))
        let batch = LocalImport(source:"test",files:["component.json":manifestData,"connector/demo.json":connector])
        let component = try await f.service.store.update { state in
            try ComponentRegistry(workspace:f.service.host.directory).install(batch,state:&state)
            return try #require(state.installed?.values.first { $0.manifest.id == "fork" }?.installation)
        }
        let state = await f.service.store.snapshot()
        let fields: [String:CJ] = ["installation":.id(component),"entry":.string("demo"),
            "declaration":.string("demo"),"origin":.string("https://api.example.com"),
            "subject":.string("sample"),"name":.string("Demo"),"scopes":.array([.string("read")]),
            "hostCapabilities":HostCapability.advertisement]
        for method in ["token","appPassword","oauth"] {
            let registration = fields.merging(["secret":.string("synthetic"),"method":.string(method)]) { _,v in v }
            await #expect(throws:ComponentAdapterError.denied) { try await f.manage("connect",registration,as:f.remote.id) }
            #expect(throws:ComponentAdapterError.denied) {
                try HostAccount(registration:.object(registration),id:UUID(),generation:UUID(),
                    owner:f.owner.id,state:state,oauth:method == "oauth")
            }
        }
        #expect(await f.service.store.snapshot().components.connections.isEmpty)
        #expect(await f.service.store.snapshot().contextRevision == state.contextRevision)
    }

    @Test func signedConnectorRequiresLiveMatchingIdentity() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let signer = OAuthDeliveryTests.Signer()
        let package = try await OAuthChannelTests.install(signer,service:f.service,device:f.remote.id)
        let installation = try #require(package.installation)
        let state = await f.service.store.snapshot()
        let fields: [String:CJ] = ["installation":.id(installation),"entry":.string("demo"),
            "declaration":.string("demo"),"origin":.string("https://api.example.com"),
            "subject":.string("oauth"),"name":.string("Demo"),"scopes":.array([.string("read")]),
            "method":.string("oauth"),"hostCapabilities":HostCapability.advertisement]
        let template = try HostAccount(registration:.object(fields),id:UUID(),generation:UUID(),
            owner:f.owner.id,state:state,oauth:true)
        for change in [["method":CJ.string("token")],["method":.string("appPassword")],
                       ["scopes":.array([.string("other")])],["endpoint":.string("https://api.example.com/")]] {
            let input = CJ.object(fields.merging(change) { _,v in v })
            #expect(throws:ComponentAdapterError.denied) {
                try HostAccount(registration:input,id:UUID(),generation:UUID(),owner:f.owner.id,state:state,
                    oauth:input["method"] == .string("oauth"))
            }
        }
        var clone = state
        clone.installed?[installation.uuidString]?.github = nil
        #expect(throws:ComponentAdapterError.denied) { try template.validateAuthorization(in:clone) }
        let provider = try #require(OAuthProvider.standardProfile(installation:installation,entry:"demo",in:state))
        let callback = try await OAuthCallback(provider:provider,expiry:.now + .seconds(30))
        defer { callback.close() }
        let (_,registration) = try await provider.begin(template,callback:callback,transport:ServiceTransport())
        var pin = registration
        pin.verifiedSubject = "resolved"
        let secret = try HostAccountSecret(access:"synthetic",oauth:pin)
        let gateway = OperationGateway(registry:ComponentRegistry(workspace:f.service.host.directory))
        var publication = fields
        publication["revision"] = .int(state.contextRevision ?? 0)
        publication["action"] = .string("connect")
        publication["workspaceID"] = .id(template.workspace)
        await #expect(throws:ComponentAdapterError.denied) {
            try await gateway.registerHostAccount(.object(publication),device:f.remote.id,service:f.service,oauth:secret)
        }
        publication["subject"] = .string("resolved")
        let result = try await gateway.registerHostAccount(.object(publication),device:f.remote.id,service:f.service,oauth:secret)
        let id = try result.identifier("connection")
        let query: [String:CJ] = ["connection":.id(id),"workspaceID":.id(template.workspace)]
        for (revision,changes,expected) in [(2,["name":CJ.string("Renamed")],"connected"),
                                           (3,["clientID":.string("changed")],"unavailable"),
                                           (4,[:],"unavailable")] {
            try await f.service.store.acceptOAuthSnapshot(signer.document(revision,fields:changes),
                keys:signer.keys,workspace:template.workspace)
            let status = try await f.manage("accountStatus",query)
            #expect(status == .object(["status":.string(expected),"canRotate":.bool(false)]))
        }
    }

    @Test func reservedOriginsKeepOldManualKeysUnusableAndRemovable() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let alias = "https://API.EXAMPLE.COM.:443/records"
        let previous = try await f.connect(["endpoint":.string(alias)])
        let before = await f.service.store.snapshot()
        let signer = OAuthDeliveryTests.Signer()
        try await OAuthDelivery.$testKeys.withValue(signer.keys) {
            for (revision,status) in [(1,"active"),(2,"disabled"),(3,"withdrawn")] {
                let bytes = try signer.document(revision,fields:["status":.string(status)])
                try await f.service.store.acceptOAuthSnapshot(bytes,keys:signer.keys,workspace:previous.workspace)
                let current = await f.service.store.snapshot()
                await #expect(throws:ComponentAdapterError.denied) {
                    try await f.manage("rotateAccount",["connection":.id(previous.id),
                        "scopes":.array([.string("list")]),"secret":.string("replacement")],as:f.remote.id)
                }
                await #expect(throws:ComponentAdapterError.denied) { try await f.connect(["endpoint":.string(alias)]) }
                #expect(throws:ComponentAdapterError.denied) { try previous.validateAuthorization(in:current) }
                let op = CJ.object(["connection":.string("main"),"execution":.object(["adapter":.string("http")])])
                let row = CJ.object(["entry":.string("source"),"origin":.string("https://api.example.com")])
                #expect(throws:ComponentAdapterError.denied) {
                    try current.checkConnection(row,id:UUID(),operation:op,definition:.object([:]))
                }
                let query: [String:CJ] = ["connection":.id(previous.id),"workspaceID":.id(previous.workspace)]
                let statusReply = try await f.manage("accountStatus",query,as:f.remote.id)
                #expect(statusReply == .object(["status":.string("unavailable"),"canRotate":.bool(false)]))
                #expect(current.components.connections[previous.id] == before.components.connections[previous.id])
                #expect(try f.vault.read(previous).access == "synthetic-access")
            }
            _ = try await f.manage("disconnect",["connection":.id(previous.id)],as:f.remote.id)
            #expect(throws:ComponentAdapterError.self) { try f.vault.read(previous) }
        }
    }
}
#endif
