#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct OAuthProfileFlowTests {
    @Test func reviewedProfileAndPendingAuthorizationHaveIndependentLifetimes() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let service = try await AidesService(host:Host(environment:["AIDES_DATA_DIR":root.path]))
        let owner = PairedDevice(name:"Host"), client = PairedDevice(name:"Client")
        try await service.store.update { state in
            state.app.devices += [owner,client]
            var profile = DeviceProfile(owner.id,alias:"Host",enabled:false)
            profile.verifiedHost = true
            state.devices = DeviceBoard()
            state.devices?.host = owner.id
            state.devices?.profiles = [profile]
        }
        let workspace = try #require(await service.store.snapshot().workspaceID)
        let gateway = OperationGateway(registry:ComponentRegistry(workspace:service.host.directory))
        let signer = OAuthDeliveryTests.Signer()
        try await OAuthDelivery.$testKeys.withValue(signer.keys) {
            let package = try await OAuthChannelTests.install(signer,service:service,device:owner.id)
            let installation = try #require(package.installation)
            func request(_ action: String, _ fields: [String:CJ]) async throws -> CJ {
                var payload = fields
                payload["workspaceID"] = .id(workspace)
                payload["action"] = .string(action)
                if action == "oauthBegin" {
                    payload["revision"] = .int(await service.store.snapshot().contextRevision ?? 0)
                }
                return try await gateway.manage(.object(payload),device:client.id,service:service)
            }
            func publish(_ revision: Int, _ fields: [String:CJ]) async throws {
                let bytes = try signer.document(revision,profile:revision,fields:fields)
                try await service.store.acceptOAuthSnapshot(bytes,keys:signer.keys,workspace:workspace)
            }
            let selection: [String:CJ] = ["installation":.id(installation),"entry":.string("demo")]
            let catalog = try await request("oauthProfiles",selection)
            #expect(catalog["availability"] == .string("available"))
            let provider = try #require(catalog["profiles"]?.list.first { $0["standard"] == .bool(true) })
            #expect(provider["callbackPath"] == .string("/oauth/demo"))
            #expect(provider["authorizationURL"] == .string("https://auth.example.com/authorize"))
            #expect(provider["nameZh"] == .string("示例"))
            #expect(provider["scopes"]?.strings == ["read"])
            #expect(provider["externalScopes"]?.strings == ["items.read"])
            #expect(catalog["reservedOrigins"]?.strings.contains("https://api.example.com") == true)
            let unscoped = try await request("oauthProfiles",[:])
            #expect(unscoped["profiles"]?.list.contains { $0["standard"] == .bool(true) } == false)
            var begin = selection
            begin["hostCapabilities"] = HostCapability.advertisement
            begin["name"] = .string("Example")
            begin["origin"] = provider["origin"]
            begin["declaration"] = provider["declaration"]
            begin["method"] = .string("oauth")
            begin["subject"] = .string("oauth")
            begin["scopes"] = provider["scopes"]
            begin["port"] = .int(51000)
            await #expect(throws:(any Error).self) { try await request("oauthBegin",begin) }
            begin["profileEpoch"] = provider["profileEpoch"]
            begin["semanticDigest"] = provider["semanticDigest"]
            let first = try await request("oauthBegin",begin)
            #expect(first["externalScopes"] == provider["externalScopes"])
            let items = try #require(URLComponents(string:first.field("authorization"))?.queryItems)
            let scopes = items.filter { $0.name == "scope" }.compactMap(\.value)
            #expect(scopes == provider["externalScopes"]?.strings)
            let query = ["flow":try #require(first["flow"])]
            try await publish(2,["name":.string("Renamed")])
            #expect(try await request("oauthPoll",query)["pending"] == .bool(true))
            let second = try await request("oauthBegin",begin)
            let other = ["flow":try #require(second["flow"])]
            try await publish(3,["status":.string("disabled")])
            #expect(try await request("oauthProfiles",selection)["availability"] == .string("disabled"))
            await #expect(throws:(any Error).self) { try await request("oauthPoll",query) }
            try await publish(4,[:])
            // Same settings as revision 1, but a new epoch after disable/restore.
            await #expect(throws:(any Error).self) { try await request("oauthPoll",other) }
            await #expect(throws:(any Error).self) { try await request("oauthBegin",begin) }
            let restored = try await request("oauthProfiles",selection)
            let current = try #require(restored["profiles"]?.list.first { $0["standard"] == .bool(true) })
            #expect(current["semanticDigest"] == provider["semanticDigest"])
            #expect(current["profileEpoch"] != provider["profileEpoch"])
            begin["profileEpoch"] = current["profileEpoch"]
            let fresh = try await request("oauthBegin",begin)
            let freshQuery = ["flow":try #require(fresh["flow"])]
            try await publish(5,["clientID":.string("new-client")])
            await #expect(throws:(any Error).self) { try await request("oauthPoll",freshQuery) }
            try await publish(6,["scopes":.object(["read":.string("items.summary")])])
            let changed = try await request("oauthProfiles",selection)
            let summary = try #require(changed["profiles"]?.list.first { $0["standard"] == .bool(true) })
            #expect(summary["scopes"] == provider["scopes"])
            #expect(summary["externalScopes"]?.strings == ["items.summary"])
            begin["profileEpoch"] = summary["profileEpoch"]
            await #expect(throws:(any Error).self) { try await request("oauthBegin",begin) }
            #expect(await service.store.snapshot().components.connections.isEmpty)
        }
    }
}
#endif
