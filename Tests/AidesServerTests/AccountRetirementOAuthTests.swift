#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct AccountRetirementOAuthTests {
    @Test(arguments:["accepted","unsupported","unconfirmed"])
    func providerOutcomeAndLocalRevocationAreIndependent(_ expected: String) async throws {
        try await OAuthGrantTests().fixture { root, transport in
            let f = try await AccountFixture(root.appending(path:"workspace"))
            let provider = try OAuthProvider(id:"demo", origin:"https://example.org", declaration:"main",
                authorize:"https://origin.test/authorize", token:"https://origin.test/token",
                revoke:expected == "unsupported" ? nil : "https://origin.test/revoke",
                client:.registered("sample"), scopes:["list","details"]) { try $0.response.field("principal") }
            var fields = f.registration
            fields["method"] = .string("oauth")
            let account = try HostAccount(registration:.object(fields), id:UUID(), generation:UUID(),
                owner:f.owner.id, state:await f.service.store.snapshot(), oauth:true)
            let callback = try await OAuthCallback(provider:provider, expiry:.now + .seconds(30))
            defer { callback.close() }
            let (_,registration) = try await provider.begin(account, callback:callback, transport:transport)
            let secret = try HostAccountSecret(access:"synthetic", refresh:"first",
                expiresAt:Int(Date.now.timeIntervalSince1970) + 3600, oauth:registration)
            try Data((expected == "unconfirmed" ? "offline" : "normal").utf8).write(to:root.appending(path:"scenario"))
            try await f.service.store.update {
                try f.vault.stage(secret, for:account)
                $0.components.connections[account.id] = try .encoding(account)
            }
            let state = await f.service.store.snapshot()
            let identity = try #require(state.accounts.links[account.id]?.account)
            let coordinator = OAuthCoordinator(providers:[provider], transport:transport)
            try await OAuthCoordinator.$current.withValue(coordinator) {
                let preview = try await f.manage("accountImpact", ["workspaceID":.id(account.workspace),
                    "account":.id(identity), "remove":.bool(false)], as:f.remote.id)
                #expect(preview["oauth"] == .int(1))
                let action = CJ.object(["action":.string("accountDisconnect"), "workspaceID":.id(account.workspace),
                    "revision":.int(state.contextRevision ?? 0), "account":.id(identity),
                    "preview":try #require(preview["preview"])])
                let gateway = OperationGateway(registry:ComponentRegistry(workspace:f.service.host.directory))
                let receipts = try await withThrowingTaskGroup(of:CJ.self, returning:[CJ].self) { group in
                    for _ in 0..<12 {
                        group.addTask { try await gateway.manage(action, device:f.remote.id, service:f.service) }
                    }
                    var replies: [CJ] = []
                    for try await reply in group { replies.append(reply) }
                    return replies
                }
                let result = try #require(receipts.first)
                #expect(receipts.count == 12 && receipts.allSatisfy { $0 == result })
                #expect(try await f.service.store.snapshot().retirementReceipts().count == 1)
                #expect(result["local"] == .string("disconnected"))
                #expect(result["cleanupPending"] == .bool(false))
                #expect(result["results"]?.list.first?["provider"] == .string(expected))
                #expect(await f.service.store.snapshot().accountState(account.id) == .disconnected)
                #expect(throws:ComponentAdapterError.self) { try f.vault.read(account) }
                let marker = root.appending(path:"revoke")
                if expected == "unsupported" {
                    #expect(!FileManager.default.fileExists(atPath:marker.path))
                } else {
                    #expect(try String(contentsOf:marker, encoding:.utf8) == "old")
                    try FileManager.default.removeItem(at:marker)
                }
                #expect(try await gateway.manage(action, device:f.remote.id, service:f.service) == result)
                #expect(!FileManager.default.fileExists(atPath:marker.path))
            }
        }
    }
}
#endif
