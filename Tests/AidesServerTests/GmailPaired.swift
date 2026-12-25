#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension GmailTests {
    func pairedSignIn(_ service: AidesService, gateway: OperationGateway, device: UUID, owner: UUID,
                      installation: UUID, workspace: UUID, peer: Peer) async throws {
        func request(_ action: String, _ details: [String:CJ], as initiator: UUID) async throws -> CJ {
            var fields = details
            fields["action"] = .string(action)
            fields["workspaceID"] = .id(workspace)
            return try await gateway.manage(.object(fields),device:initiator,service:service)
        }
        let source = ["installation":CJ.id(installation),"entry":.string("gmail")]
        let available = try await request("oauthProfiles",source,as:device)
        #expect(available["availability"] == .string("available"))
        #expect(available["profiles"]?.list.contains { $0["id"] == .string("gmailagent") } == false)
        let initial = await service.store.snapshot()
        let fields: [String:CJ] = [
            "revision":.int(initial.contextRevision ?? 0),"hostCapabilities":HostCapability.advertisement,
            "installation":.id(installation),"entry":.string("gmail"),"declaration":.string("gmail"),
            "name":.string("Paired"),"method":.string("oauth"),"subject":.string("oauth"),
            "origin":.string(GmailOAuth.origin),"port":.int(50129),"scopes":.array([.string("mail.list")])]
        let installed = try #require(initial.installed?[installation.uuidString])
        try await service.store.update { state in
            state.installed?[installation.uuidString]?.github = nil
        }
        let untrusted = try await request("oauthProfiles",source,as:device)
        #expect(untrusted["availability"] == .string("untrustedComponent"))
        #expect(untrusted["profiles"]?.list.contains { $0["id"] == .string("gmail") } == false)
        await #expect(throws:ComponentAdapterError.denied) { try await request("oauthBegin",fields,as:device) }
        try await service.store.update { state in
            state.installed?[installation.uuidString] = installed
        }
        let invalid = fields.merging(["scopes":CJ.array([.string("mail.list"),.string("mail.agent")])]) { $1 }
        await #expect(throws:ComponentAdapterError.denied) { try await request("oauthBegin",invalid,as:device) }
        let begin = try await request("oauthBegin",fields,as:device)
        let query = try #require(URLComponents(string:begin.field("authorization"))?.queryItems)
        let params = Dictionary(uniqueKeysWithValues:query.map { ($0.name,$0.value ?? "") })
        #expect(params["redirect_uri"] == "http://127.0.0.1:50129/oauth/gmail")
        #expect(params["access_type"] == "offline" && params["include_granted_scopes"] == "false")
        #expect(params["code_challenge_method"] == "S256" && params["code_verifier"] == nil)
        #expect(params["client_secret"] == nil && params["scope"] == GmailOAuth.prefix + "gmail.readonly openid")
        let response = "/oauth/gmail?state=" + (try #require(params["state"])) +
            "&iss=https%3A%2F%2Faccounts.google.com&code=approved"
        let payload = ["flow":try #require(begin["flow"]),"response":CJ.string(response)]
        await #expect(throws:ComponentAdapterError.denied) { try await request("oauthPoll",payload,as:owner) }
        try peer.scenario("normal")
        let result = try await request("oauthPoll",payload,as:device)
        let id = try result.identifier("connection")
        await #expect(throws:ComponentAdapterError.denied) { try await request("oauthPoll",payload,as:device) }
        let state = await service.store.snapshot()
        let account = try HostAccount.decode(#require(state.components.connections[id]))
        #expect(account.owner == owner && account.authorizedBy == device && account.subject == Self.subject)
        let vault = HostAccountVault(host:service.host)
        let secret = try vault.read(account)
        #expect(secret.oauth?.verifiedSubject == Self.subject)
        let different = try GmailOAuth.profile("456-other.apps.googleusercontent.com")
        #expect(!different.accepts(secret,for:account))
        let disabled = OAuthCoordinator(providers:[],transport:peer.transport)
        try await OAuthCoordinator.$current.withValue(disabled) {
            #expect(try await request("oauthProfiles",source,as:device)["availability"] == .string("missingReview"))
            await #expect(throws:ComponentAdapterError.unavailable) {
                try await disabled.credential(account,host:service.host,store:service.store,check:{})
            }
            let retirement = ["connection":CJ.id(id),"revision":.int(state.contextRevision ?? 0)]
            let removed = try await request("disconnect",retirement,as:device)
            #expect(removed["local"] == .string("disconnected") && removed["provider"] == .string("accepted"))
            #expect(throws:ComponentAdapterError.self) { try vault.read(account) }
        }
    }
}
#endif
