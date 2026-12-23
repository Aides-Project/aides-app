#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct OAuthPairedFastmailTests {
    @Test func firstLoginUsesThePrimaryJMAPAccount() async throws {
        try await FastmailTests().loopback { peer in
            let coordinator = OAuthCoordinator(transport:peer.transport)
            try await OAuthCoordinator.$current.withValue(coordinator) {
                let fixture = try await AccountFixture(peer.root.appending(path:"workspace"))
                let service = fixture.service
                let registry = ComponentRegistry(workspace:service.host.directory)
                let gateway = OperationGateway(registry:registry)
                let manifest = #"""
                {"id":"webmail","name":"Mail","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
                 "connectors":[{"id":"fastmail","name":"Mail","entry":"connector/mail.json"}]}
                """#
                let connector = #"""
                {"connections":[{"id":"fastmail","origin":"\#(JMAPSession.origin)"}],
                 "operations":[{"id":"status","name":"Status","effects":["read"],"availability":["view"],
                  "connection":"fastmail","input":{"type":"object"},"output":{"type":"object"},
                  "execution":{"adapter":"host","capability":"account","action":"status","version":1}}]}
                """#
                let archive = LocalImport(source:"mail",files:["component.json":Data(manifest.utf8),
                    "connector/mail.json":Data(connector.utf8)])
                let installation = try await service.store.update { state in
                    try registry.install(archive,state:&state)
                    return try #require(state.installed?.values.first { $0.manifest.id == "webmail" }?.installation)
                }
                let state = await service.store.snapshot()
                let workspace = try #require(state.workspaceID)
                func request(_ action: String, _ fields: [String:CJ]) async throws -> CJ {
                    var payload = fields
                    payload["action"] = .string(action)
                    payload["workspaceID"] = .id(workspace)
                    return try await gateway.manage(.object(payload),device:fixture.remote.id,service:service)
                }
                let catalog = try await request("oauthProfiles",["installation":.id(installation),"entry":.string("fastmail")])
                let profile = try #require(catalog["profiles"]?.list.first { $0["id"] == .string("fastmail") })
                #expect(profile["verifiesIdentity"] == .bool(true))
                let start = try await request("oauthBegin",[
                    "revision":.int(state.contextRevision ?? 0),"hostCapabilities":HostCapability.advertisement,
                    "installation":.id(installation),"entry":.string("fastmail"),"origin":.string(JMAPSession.origin),
                    "declaration":.string("fastmail"),"name":.string("Mail"),"method":.string("oauth"),
                    "subject":.string("oauth"),"scopes":.array([.string("mail.list")]),"port":.int(50000)])
                let items = try #require(URLComponents(string:start.field("authorization"))?.queryItems)
                let nonce = try #require(items.first { $0.name == "state" }?.value)
                let target = "/oauth/fastmail?code=approved&state=" + nonce + "&iss=" + JMAPSession.origin
                let result = try await request("oauthPoll",["flow":try #require(start["flow"]),"response":.string(target)])
                let id = try result.identifier("connection")
                let account = try HostAccount.decode(#require(await service.store.snapshot().components.connections[id]))
                #expect(account.subject == "A" && account.authorizedBy == fixture.remote.id && account.owner == fixture.owner.id)
                #expect(account.projection["subject"] == nil && result.objectValue?.keys.sorted() == ["connection"])
                _ = try await coordinator.credential(account,host:service.host,store:service.store,check:{})
                let receipt = try await fixture.manage("disconnect",["connection":.id(id)])
                #expect(receipt["provider"] == .string("accepted"))
                #expect(throws:(any Error).self) { try fixture.vault.read(account) }
            }
        }
    }
}
#endif
