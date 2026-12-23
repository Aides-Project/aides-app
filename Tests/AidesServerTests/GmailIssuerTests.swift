#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GmailIssuerTests {
    @Test func pairedHostChecksBothGoogleResponsesIndependently() throws {
        let human = try GmailOAuth.profile(GmailTests.client)
        let agent = try GmailAgentOAuth.profile(GmailAgentOAuthTests.review())
        for (provider,other) in [(human,agent),(agent,human)] {
            #expect(provider.issuer == "https://accounts.google.com")
            let callback = try OAuthCallback(provider:provider,port:53000,expiry:.now + .seconds(10))
            defer { callback.close() }
            let query = "?state=" + callback.state + "&code=fixture"
            let path = provider.callbackPath
            let valid = query + "&iss=https%3A%2F%2Faccounts.google.com"
            for bad in [path + query,path + query + "&iss=accounts.google.com",
                        path + query + "&iss=https://accounts.google.com.example",
                        path + valid + "&%69ss=https://accounts.google.com",other.callbackPath + valid] {
                #expect(throws:ComponentAdapterError.denied) { try callback.consume(bad) }
            }
            #expect(try callback.consume(path + valid) == .code("fixture"))
            #expect(throws:ComponentAdapterError.denied) { try callback.consume(path + valid) }
        }
    }
}
#endif
