#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct OAuthClientCallbackTests {
    private func provider() throws -> OAuthProvider {
        try OAuthProvider(id:"sample",origin:"https://example.org",declaration:"main",
                          authorize:"https://origin.test/authorize",token:"https://origin.test/token",
                          issuer:"https://origin.test",client:.registered("sample"),scopes:["list"]) { _ in "user" }
    }

    @Test func clientPortAndIssuer() throws {
        let profile = try provider()
        for port in [-1,0,443,1023,65536,Int.max] {
            #expect(throws:ComponentAdapterError.invalid) {
                try OAuthCallback(provider:profile,port:port,expiry:.now + .seconds(5))
            }
        }
        let callback = try OAuthCallback(provider:profile,port:50000,expiry:.now + .seconds(5))
        defer { callback.close() }
        #expect(callback.onClient)
        #expect(callback.redirect == "http://127.0.0.1:50000/oauth/sample")
        #expect(try callback.consume() == nil)
        let target = "/oauth/sample?state=" + callback.state + "&code=a%2B"
        let valid = target + "&iss=https%3A%2F%2Forigin.test"
        for invalid in [target,target + "&iss=https://wrong.test",valid + "&iss=https://origin.test",
                        valid + "&%63ode=second",valid + "&refresh_token=none",valid + "#x",
                        valid + "&error=no",valid + "&%73tate=other",valid + "&invalid=%QQ",
                        "http://127.0.0.1:50000" + valid,valid.replacingOccurrences(of:"sample?",with:"other?"),
                        valid.replacingOccurrences(of:callback.state,with:"bad")] {
            #expect(throws:ComponentAdapterError.denied) { try callback.consume(invalid) }
        }
        #expect(try callback.consume(valid) == .code("a+"))
        #expect(throws:ComponentAdapterError.denied) { try callback.consume(valid) }
    }

    @Test func reuseExpiryAndMode() async throws {
        let provider = try provider()
        let local = try await OAuthCallback(provider:provider,expiry:.now + .seconds(5))
        defer { local.close() }
        let expired = try OAuthCallback(provider:provider,port:52000,expiry:.now)
        let closed = try OAuthCallback(provider:provider,port:52000,expiry:.now + .seconds(5))
        closed.close()
        for callback in [local,expired,closed] {
            let target = "/oauth/sample?state=" + callback.state + "&code=x&iss=https://origin.test"
            #expect(throws:ComponentAdapterError.denied) { try callback.consume(target) }
        }
        let other = try OAuthCallback(provider:provider,port:52000,expiry:.now + .seconds(5))
        #expect(other.state != closed.state && other.verifier != closed.verifier)
        let denial = "/oauth/sample?state=" + other.state + "&error=access_denied&iss=https://origin.test"
        #expect(try other.consume(denial) == .denied)
        #expect(throws:ComponentAdapterError.denied) { try other.consume(denial) }
    }
}
#endif
