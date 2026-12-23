import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct GmailCallbackTests {
    @Test(arguments:["gmail","gmailagent"])
    func pairedBrowserRequiresGoogleIssuerAndOriginalPurpose(_ purpose: String) async throws {
        let receiver = try await OAuthLoopbackReceiver(.component,timeout:.seconds(10))
        defer { receiver.close() }
        let issuer = "https://accounts.google.com"
        let endpoint = issuer + "/o/oauth2/v2/auth"
        let path = "/oauth/" + purpose
        let loopback = "http://127.0.0.1:" + String(receiver.port)
        let state = String(repeating:"a",count:64)
        var url = try #require(URLComponents(string:endpoint))
        url.queryItems = [
            .init(name:"redirect_uri",value:loopback + path),.init(name:"state",value:state),
            .init(name:"response_type",value:"code"),.init(name:"client_id",value:"fixture-" + purpose),
            .init(name:"code_challenge_method",value:"S256"),.init(name:"code_challenge",value:String(repeating:"s",count:43))
        ]
        let profile = ComponentJSON.object(["issuer":.string(issuer),"callbackPath":.string(path),
                                            "authorizationURL":.string(endpoint)])
        let response = profile.updating("authorization",.string(try #require(url.string)))
        let destination = try ComponentAccountAccess.verifiedAuthorization(response,profile:profile)
        try receiver.arm(authorizationURL:destination,callbackPath:path,issuer:issuer)
        let session = URLSession(configuration:.ephemeral)
        defer { session.invalidateAndCancel() }
        func submit(_ target: String) async throws -> Int? {
            let address = try #require(URL(string:loopback + target))
            let (_,reply) = try await session.data(from:address)
            return (reply as? HTTPURLResponse)?.statusCode
        }
        let other = purpose == "gmail" ? "/oauth/gmailagent" : "/oauth/gmail"
        let query = "?state=" + state + "&code=fixture"
        let valid = query + "&iss=https%3A%2F%2Faccounts.google.com"
        for bad in [path + query, path + query + "&iss=https://accounts.google.com.example",
                    path + valid + "&%69ss=" + issuer, other + valid] {
            #expect(try await submit(bad) == 400)
        }
        #expect(try await submit(path + valid) == 200)
        let result = try await receiver.receive()
        #expect(result.issuer == issuer && result.rawTarget == path + valid)
    }
}
