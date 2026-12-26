import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupHubSpotMCPOAuthTests {
    private func review(expiry: Date = Date.now.addingTimeInterval(60),
                        omit: String? = nil, checks: Set<HubSpotReview.Check> = Set(HubSpotReview.Check.allCases)) -> HubSpotReview {
        let tools = HubSpotReview.Tool.allCases.map(\.rawValue) + [HubSpotReview.identity]
        let pins = Dictionary(uniqueKeysWithValues:tools.enumerated().map {
            ($0.element, String(repeating:String($0.offset),count:64))
        }).filter { $0.key != omit }
        return HubSpotReview(repositoryID:42,gateway:"https://relay.example.com",clientID:"workspaceOnly",
                             isTest:true,revision:1,expires:expiry,checks:checks,pins:pins)
    }

    @Test func incompleteReviewDoesNotProduceAClient() throws {
        for row in [review(expiry:.distantPast),review(omit:"search_crm_objects"),review(checks:[.descriptors])] {
            #expect(throws:ComponentAdapterError.unavailable) { try row.authorization() }
        }
        let row = review()
        let wrong = try MCPAuthorization(id:"other",resource:"https://other.example.com",issuer:row.issuer,
            authorize:row.issuer+"/authorize",token:row.issuer+"/token",client:.registered(row.clientID),scopes:["read":"read"])
        #expect(throws:ComponentAdapterError.denied) { try row.profile(for:wrong) }
    }

    @Test func interactiveDesktopBindsPKCEStateIssuerAndResource() async throws {
        let row = review(), profile = try row.profile(for:row.authorization())
        let account = try HostAccount.decode(.object([
            "id":.id(UUID()), "generation":.id(UUID()), "workspace":.id(UUID()), "owner":.id(UUID()),
            "installation":.id(UUID()), "entry":.string("hubspot"), "declaration":.string("hubspot"),
            "origin":.string(HubSpotReview.resource), "name":.string("Test"),
            "subject":.string("oauth"), "method":.string("oauth"), "privateNetwork":.bool(false),
            "permissions":.array([.string("read")])
        ]))
        let callback = try OAuthCallback(provider:profile,port:48123,expiry:.now + .seconds(60))
        defer { callback.close() }
        let (url,registration) = try await profile.begin(account,callback:callback,transport:.init())
        let items = try #require(URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems)
        let fields = Dictionary(uniqueKeysWithValues:items.map { ($0.name,$0.value ?? "") })
        #expect(url.absoluteString.hasPrefix(row.issuer + "/authorize?"))
        #expect(fields == [
            "resource":HubSpotReview.resource, "scope":"read", "state":callback.state, "response_type":"code",
            "client_id":row.clientID, "redirect_uri":"http://127.0.0.1:48123/oauth/hubspot",
            "code_challenge":OAuthProvider.challenge(callback.verifier), "code_challenge_method":"S256"
        ])
        #expect(registration.client == row.clientID)
        let target = "/oauth/hubspot?code=sample&state=" + callback.state + "&iss=" + row.issuer
        #expect(throws:ComponentAdapterError.denied) { try callback.consume(target + "2") }
        #expect(throws:ComponentAdapterError.denied) { try callback.consume(target + "&state=duplicate") }
        #expect(try callback.consume(target) == .code("sample"))
        #expect(throws:ComponentAdapterError.denied) { try callback.consume(target) }
    }

    @Test func rejectGrantDriftOnExchangeAndRotation() throws {
        let row = review()
        let fields: [String:CJ] = [
            "iss":.string(row.issuer), "aud":.string(HubSpotReview.resource), "scope":.string("read"),
            "token_type":.string("Bearer"), "expires_in":.int(900), "access_token":.string("synthetic"),
            "refresh_token":.string(String(repeating:"r",count:43)), "sub":.string("12:34")
        ]
        #expect(try row.validate(.object(fields),requested:["read"]) == "12:34")
        let changes: [[String:CJ]] = [
            ["iss":.string(row.issuer + "/")], ["aud":.string(HubSpotReview.resource + "/")],
            ["aud":.string(row.clientID)], ["aud":.array([.string(HubSpotReview.resource),.string("other")])],
            ["scope":.string("read write")], ["expires_in":.int(0)], ["refresh_token":.string("bad")],
            ["sub":.string("12:034")], ["sub":.string("12:34:56")], ["sub":.string("12")], ["extra":.null]
        ]
        for change in changes {
            let body = CJ.object(fields.merging(change) { _,new in new })
            #expect(throws:ComponentAdapterError.denied) { try row.validate(body,requested:["read"]) }
        }
    }
}
