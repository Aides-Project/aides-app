#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct OAuthIdentityProofTests {
    @Test func graphTenantAndObjectAreBothMandatory() throws {
        let outlook = try OutlookOAuth.profile(UUID()), drive = try OneDriveOAuth.profile(UUID())
        let microsoft = try #require(outlook.identityNamespace)
        #expect(microsoft == drive.identityNamespace && drive.verifiesIdentity)
        #expect(outlook.callbackPath != drive.callbackPath)
        let workspace = UUID(), id = OneDriveTests.subject
        let proof = try #require(try microsoft.proof(subject:id,workspace:workspace))
        #expect(microsoft.contains(proof))
        #expect(try microsoft.proof(subject:id,workspace:UUID()) != proof)
        #expect(try microsoft.proof(subject:id + "B",workspace:workspace) != proof)
        #expect(try microsoft.proof(subject:"9188040d-6c67-4c5b-b112-36a304b66dad:A",workspace:workspace) != proof)
        for invalid in ["name@example.org","A",id + ":extra", "unknown:A"] {
            #expect(try microsoft.proof(subject:invalid,workspace:workspace) == nil)
        }
        #expect(try !String(decoding:JSONEncoder().encode(proof),as:UTF8.self).contains(id))
    }

    @Test func standardSubjectCannotCrossAClientOrAnEpoch() async throws {
        let example = OAuthGrantTests.Example()
        let provider = try example.provider()
        let first = try #require(provider.identityNamespace)
        #expect(try example.provider(changes:["name":.string("Renamed")]).identityNamespace == first)
        #expect(try example.provider(changes:["clientID":.string("different")]).identityNamespace != first)
        #expect(try example.provider(revision:2,epoch:2).identityNamespace != first)
        #expect(try example.provider(changes:["identityField":.string("email")]).identityNamespace == nil)
        #expect(try first.proof(subject:"name@example.org",workspace:example.workspace) == nil)
        #expect(try first.proof(subject:"é",workspace:example.workspace) !=
                first.proof(subject:"e\u{301}",workspace:example.workspace))
        try await OAuthGrantTests().fixture { root,transport in
            let secret = try await example.authorize(root,transport,"normal")
            let account = try example.account("trusted-user")
            let proof = try OAuthIdentityChoice.proof(account,secret:secret,provider:provider)
            #expect(proof != nil)
            #expect(try OAuthIdentityChoice.proof(example.account("different"),secret:secret,provider:provider) == nil)
            #expect(try OAuthIdentityChoice.proof(account,secret:HostAccountSecret(access:"fake"),
                                                  provider:provider) == nil)
        }
    }

    @Test func adapterBoundaries() throws {
        let manual = try GmailOAuth.profile(GmailTests.client)
        let agent = try GmailAgentOAuth.profile(GmailAgentOAuthTests.review())
        #expect(manual.verifiesIdentity && agent.verifiesIdentity)
        #expect(manual.identityNamespace == agent.identityNamespace)
        #expect(manual.callbackPath != agent.callbackPath && manual.origin != agent.origin)
        #expect(try FastmailOAuth.profile().identityNamespace != manual.identityNamespace)
        let impostor = try OAuthProvider(id:"outlook",origin:"https://example.org",declaration:"outlook",
            authorize:"https://example.org/authorize",token:"https://example.org/token",
            client:.registered("sample"),scopes:["mail.list"]) { _ in "same label" }
        #expect(impostor.identityNamespace == nil)
    }
}
#endif
