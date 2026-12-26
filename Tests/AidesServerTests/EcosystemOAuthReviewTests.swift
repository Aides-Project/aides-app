#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcosystemOAuthReviewTests {
    private func review(_ revision: String = "isolated-1") throws -> EcosystemOAuthReview {
        try EcosystemOAuthReview(family:.google,component:"tasks",repositoryID:10,
            scopeMap:["read":"tasks.read","write":"tasks.write"],requiredScopes:["openid"],reviewID:revision)
    }

    @Test func restrictProductAndDeclaration() throws {
        let grant = try review()
        #expect(try grant.requested(["read"]) == ["openid","tasks.read"])
        #expect(throws:ComponentAdapterError.denied) { try grant.requested([]) }
        #expect(throws:ComponentAdapterError.denied) { try grant.requested(["other"]) }
        let updatedDigest = try review("isolated-2").digest()
        #expect(try grant.digest() != updatedDigest)
        func accepts(_ id: String, _ host: String) -> Bool {
            grant.permits(id:id,origin:"https://" + host,declaration:id,scopes:["read","write"])
        }
        #expect(accepts("googletasks","tasks.googleapis.com"))
        #expect(accepts("googletasksagent","tasksmcp.googleapis.com"))
        #expect(!accepts("googletasks","tasksmcp.googleapis.com"))
        #expect(!accepts("googletasksagent","tasks.googleapis.com"))
        #expect(!accepts("googletasks","drive.googleapis.com"))
        #expect(!accepts("googlecalendar","www.googleapis.com"))
        #expect(!accepts("gmail","gmail.googleapis.com"))
        #expect(EcosystemOAuthReview.acceptsGraph(entry:"mstodo",declaration:"mstodo",origin:OutlookOAuth.origin))
        #expect(!EcosystemOAuthReview.acceptsGraph(entry:"mstodo",declaration:"outlook",origin:OutlookOAuth.origin))
        #expect(!EcosystemOAuthReview.acceptsGraph(entry:"mstodoagent",declaration:"mstodoagent",origin:OutlookOAuth.origin))
        #expect(!EcosystemOAuthReview.acceptsGraph(entry:"mstodo",declaration:"mstodo",origin:"https://graph.microsoft.com:444"))
    }

    @Test func approvalRevisionAndSelectionAreIndependentFromIdentity() async throws {
        let grant = try review()
        func provider(_ review: EcosystemOAuthReview) throws -> OAuthProvider {
            try OAuthProvider(id:"googletasks",origin:"https://tasks.googleapis.com",declaration:"googletasks",
                authorize:"https://auth.example.com/login",token:"https://auth.example.com/token",
                client:.registered("synthetic"),scopes:["read","write"],rotating:false,ecosystem:review,
                requested:review.requested,verify:{ _ in "test-user" })
        }
        let adapter = try provider(grant)
        let changed = try provider(review("isolated-2"))
        let callback = try OAuthCallback(provider:adapter,port:52001,expiry:.now + .seconds(30))
        defer { callback.close() }
        let sample = try OAuthGrantTests.Example().account("oauth")
        var fields = try #require(CJ.encoding(sample).objectValue)
        fields["entry"] = .string(adapter.id)
        fields["origin"] = .string(adapter.origin)
        fields["declaration"] = .string(adapter.declaration)
        let pending = try HostAccount.decode(.object(fields))
        let (url,pin) = try await adapter.begin(pending,callback:callback,transport:ServiceTransport())
        let query = try #require(URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems)
        #expect(query.filter { $0.name == "scope" }.map(\.value) == ["openid tasks.read"])
        var verified = pin
        verified.verifiedSubject = "test-user"
        let secret = try HostAccountSecret(access:"synthetic-a",refresh:"synthetic-b",
            expiresAt:Int(Date.now.timeIntervalSince1970) + 600,oauth:verified)
        fields["subject"] = .string("test-user")
        let active = try HostAccount.decode(.object(fields))
        #expect(adapter.accepts(secret,for:active))
        #expect(!changed.accepts(secret,for:active))
        #expect(adapter.identityNamespace == changed.identityNamespace)
        fields["permissions"] = .array([.string("read"),.string("write")])
        let expanded = try HostAccount.decode(.object(fields))
        #expect(!adapter.accepts(secret,for:expanded))
    }
}
#endif
