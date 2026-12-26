#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupH01XeroTests {
    private func provider() throws -> OAuthProvider {
        try GroupXeroOAuth.profile(.init(clientID:String(repeating:"A",count:32),
            repositoryID:123,revision:1,testing:true,checks:Set(GroupXeroOAuth.Registration.Check.allCases),
            expires:.now.addingTimeInterval(600)))
    }

    @Test func appLinkOnlyAndOneCallbackAtTheExactReviewedScope() async throws {
        try await XeroAppLink.$fixtureClientID.withValue(String(repeating:"A",count:32)) {
            let client = try provider()
            var launch: [String:CJ] = ["entry":.string("xero"),"declaration":.string("xero"),
                                       "origin":.string(XeroAppLink.origin),"appLink":.bool(true)]
            #expect(try OAuthCoordinator.usesAppLink(.object(launch)))
            launch["port"] = .int(52499)
            #expect(throws:ComponentAdapterError.denied) { try OAuthCoordinator.usesAppLink(.object(launch)) }
            #expect(throws:ComponentAdapterError.invalid) {
                try OAuthCallback(provider:client,port:52499,expiry:.now + .seconds(60))
            }
            await #expect(throws:ComponentAdapterError.denied) {
                try await OAuthCallback(provider:client,expiry:.now + .seconds(60))
            }
            let account = try HostAccount.decode(.object(["id":.id(UUID()),"generation":.id(UUID()),
                "workspace":.id(UUID()),"owner":.id(UUID()),"installation":.id(UUID()),
                "entry":.string("xero"),"declaration":.string("xero"),"origin":.string(client.origin),
                "name":.string("Test"),"subject":.string("oauth"),"method":.string("oauth"),
                "privateNetwork":.bool(false),"permissions":.array([.string("invoices.read")])]))
            let callback = try OAuthCallback(provider:client,appLink:true,expiry:.now + .seconds(60))
            defer { callback.close() }
            let (url,_) = try await client.begin(account,callback:callback,transport:ServiceTransport())
            #expect(url.absoluteString.hasPrefix(XeroAppLink.authorize + "?"))
            #expect(callback.redirect == XeroAppLink.redirect)
            let base = callback.redirect + "?state=" + callback.state
            let target = base + "&code=first"
            let scope = "&scope=accounting.invoices.read+openid%20offline_access"
            for invalid in [target + scope + "+accounting.reports.profitandloss.read",
                            target + "&scope=openid",target + "&issuer=x",target + "&code=second",
                            target + "&session_state=%20",target + "&foo=1",target + "&error=access_denied",
                            target + "#fragment",target.replacingOccurrences(of:"aides.dev",with:"aides.dev.example.org"),
                            base + "&error=other"] {
                #expect(throws:ComponentAdapterError.denied) { try callback.consume(invalid) }
            }
            #expect(try callback.consume(target + scope + "&session_state=X") == .code("first"))
            #expect(throws:ComponentAdapterError.denied) { try callback.consume(target) }
        }
    }
}
#endif
