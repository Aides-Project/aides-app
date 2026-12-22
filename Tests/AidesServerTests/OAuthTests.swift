#if DEBUG
import AidesCore
import Foundation
import NIOHTTP1
import Testing
@testable import AidesServer

private func provider(client: OAuthClient = .registered("sample"), issuer: String? = nil) throws -> OAuthProvider {
    try OAuthProvider(id:"demo",origin:"https://example.org",declaration:"main",
                      authorize:"https://origin.test/authorize",token:"https://origin.test/token",
                      revoke:"https://origin.test/revoke",issuer:issuer,client:client,scopes:["list","details"]) { proof in
        try proof.response.field("principal")
    }
}

private func callbackStatus(_ uri: String) async throws -> Int {
    let session = URLSession(configuration:.ephemeral)
    defer { session.invalidateAndCancel() }
    let (_, response) = try await session.data(from:#require(URL(string:uri)))
    return try #require((response as? HTTPURLResponse)?.statusCode)
}

struct OAuthTests {
    @Test func pkce() throws {
        #expect(OAuthProvider.challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk") ==
                "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        #expect(throws:ComponentAdapterError.self) { try provider(client:.registered("")) }
        #expect(throws:ComponentAdapterError.self) { try provider(issuer:"imaps://mail.example.com:993") }
    }

    @Test func callbackBinding() throws {
        func response(_ uri: String, _ host: String = "127.0.0.1:9999") -> OAuthCallback.Response? {
            let head = HTTPRequestHead(version:.http1_1,method:.GET,uri:uri,headers:HTTPHeaders([("Host",host)]))
            return OAuthCallback.response(head,authority:"127.0.0.1:9999",path:"/oauth/demo",state:"nonce",issuer:nil)
        }
        let target = "/oauth/demo?state=nonce&code=ok"
        #expect(response(target) == .code("ok"))
        #expect(response(target,"localhost:9999") == nil)
        #expect(response(target,"127.0.0.1:9988") == nil)
        #expect(response("/oauth/other?state=nonce&code=ok") == nil)
        #expect(response("/oauth/%64emo?state=nonce&code=ok") == nil)
        #expect(response("/oauth/demo?state=nonce&error=access_denied") == .denied)
        for extra in ["&error=no","&iss=other","&code=again","&%73tate=nonce","&access_token=fake","#x"] {
            #expect(response(target + extra) == nil)
        }
    }

    @Test func loopback() async throws {
        let cb = try await OAuthCallback(provider:provider(issuer:"https://origin.test"),expiry:.now + .seconds(5))
        defer { cb.close() }
        let uri = cb.redirect + "?code=a%2Bb&state=" + cb.state
        #expect(try cb.consume() == nil)
        #expect(try await callbackStatus(uri) == 400)
        #expect(try await callbackStatus(uri + "&iss=https://origin.test") == 200)
        #expect(try cb.consume() == .code("a+b"))
        #expect(throws:ComponentAdapterError.self) { try cb.consume() }
        let expired = try await OAuthCallback(provider:provider(),expiry:.now)
        defer { expired.close() }
        #expect(try await callbackStatus(expired.redirect + "?code=ok&state=" + expired.state) == 400)
        #expect(throws:ComponentAdapterError.self) { try expired.consume() }
    }
}
#endif
