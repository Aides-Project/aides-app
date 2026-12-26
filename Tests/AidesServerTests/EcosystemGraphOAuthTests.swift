#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcosystemGraphOAuthTests {
    typealias Graph = EcosystemGraphOAuth
    private static let required: Set<String> = ["User.Read", "openid", "offline_access"]

    static let checks: Set<TrustedOAuth.Check> = [
        .publicClient,.loopbackPKCE,.identity,.refresh,.revocation,.distribution,
        .humanOnly,.regionalAccess,.adminAccess,.delegated,.scopeMapping,.apiPermissions
    ]

    private func row(_ product: Graph.Product = .mstodo, client: UUID = UUID(),
                     environment: TrustedOAuth.Environment = .testing, repository: Int = 1,
                     checks: Set<TrustedOAuth.Check> = Self.checks,
                     scopes: Set<String> = ["Tasks.Read","Tasks.ReadWrite"]) -> Graph.Registration {
        .init(product:product,environment:environment,client:client,repositoryID:repository,
              reviewNumber:1,checks:checks,scopes:Self.required.union(scopes))
    }

    private func reviewed(_ rows: [Graph.Registration], reserved: Set<UUID> = []) -> [OAuthProvider] {
        Graph.providers(rows,in:.testing,reserved:reserved)
    }

    @Test func reviewsCannotBorrowAnotherEnvironmentClientRepositoryOrGrant() throws {
        let client = UUID()
        let read = row(client:client,scopes:["Tasks.Read"])
        let notes = row(.onenote,repository:2,scopes:["Notes.Read"])
        #expect(reviewed([read]).first?.scopes == ["read"])
        #expect(reviewed([read],reserved:[client]).isEmpty)
        #expect(reviewed([row(repository:0)]).isEmpty)
        for check in Self.checks {
            #expect(reviewed([row(checks:Self.checks.subtracting([check]))]).isEmpty)
        }
        #expect(reviewed([row(environment:.production)]).isEmpty)
        #expect(reviewed([row(client:client,environment:.production),read]).isEmpty)
        #expect(reviewed([read, row()]).isEmpty)
        #expect(reviewed([read,row(.onenote,repository:1,scopes:["Notes.Read"])]).isEmpty)
        #expect(reviewed([read,row(.onenote,client:client,repository:2,scopes:["Notes.Read"])]).isEmpty)
        #expect(reviewed([read,row(),notes]).map(\.id) == ["onenote"])
        for bad in [["Tasks.ReadWrite"], ["Mail.Read"], ["Tasks.Read", "Files.Read"], ["Notes.Read.All"]] {
            #expect(reviewed([row(scopes:Set(bad))]).isEmpty)
        }
        let profile = try #require(reviewed([read]).first)
        #expect(profile.identityNamespace?.domain == "microsoft-graph")
        #expect(profile.ecosystem?.component == "tasks")
        #expect(profile.ecosystem?.requiredScopes == Self.required)
        #expect(profile.ecosystem?.scopeMap == ["read":"Tasks.Read"])
        let changedScopes = try #require(reviewed([row(client:client)]).first)
        let changedRepo = try #require(reviewed([row(client:client,repository:2,scopes:["Tasks.Read"])]).first)
        #expect(!profile.sameAuthorization(as:changedScopes))
        #expect(!profile.sameAuthorization(as:changedRepo))
    }

    @Test func advisoryCallbackIsBoundToOneProductAndOneState() throws {
        for (product,permission) in [(Graph.Product.outlookcalendar,"Calendars.Read"),(.mstodo,"Tasks.Read"),(.onenote,"Notes.Read")] {
            let profile = try #require(reviewed([row(product,scopes:[permission])]).first)
            let callback = try OAuthCallback(provider:profile,port:53080,expiry:.now + .seconds(30))
            defer { callback.close() }
            let query = "?error=access_denied&error_description=AADSTS90094%3A+private&state=" + callback.state
            #expect(throws:ComponentAdapterError.denied) { try callback.consume("/oauth/outlook" + query) }
            #expect(throws:ComponentAdapterError.denied) { try callback.consume(profile.callbackPath + query + "x") }
            #expect(try callback.consume(profile.callbackPath + query) == .entra(.adminConsentRequired))
            #expect(throws:ComponentAdapterError.denied) { try callback.consume(profile.callbackPath + query) }
        }
        let fields = ["error":"access_denied","error_description":"AADSTS53003: private"]
        #expect(EntraRefusal.callback(path:"/oauth/mstodo",fields:fields) == .organizationPolicy)
        #expect(EntraRefusal.callback(path:"/oauth/mstodoagent",fields:fields) == nil)
    }
}
#endif
