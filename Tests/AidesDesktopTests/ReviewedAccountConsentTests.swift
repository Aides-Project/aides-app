import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ReviewedAccountConsentTests {
    private func profile(_ id: String) -> ComponentJSON {
        .object(["id":.string(id),"declaration":.string(id),"origin":.string("https://api.example"),
                 "scopes":.array([.string("read"),.string("add")]),
                 "scopeMap":.object(["read":.string("data:read"),"add":.string("task:add")]),
                 "externalScopes":.array([.string("data:read"),.string("task:add")]),
                 "verifiesIdentity":.bool(true),"callbackPath":.string("/oauth/" + id),
                 "authorizationURL":.string("https://login.example/authorize")])
    }

    private func allowed(_ profile: ComponentJSON, _ response: ComponentJSON, _ selected: [String]) -> Bool {
        (try? ComponentAccountAccess.verifiedAuthorization(response,profile:profile,
            selected:.array(selected.map(ComponentJSON.string)))) != nil
    }

    private func signed(_ id: String) -> ComponentJSON {
        profile(id).updating("standard",.bool(true)).updating("native",.bool(true))
            .updating("minimumCapability",.number(2)).updating("name",.string(id))
            .updating("semanticDigest",.string("demo")).updating("profileEpoch",.number(4))
    }

    @Test func nativeProfileRequiresReviewedHostAndExactGrant() {
        let approval = signed("todoist")
        let choice = ComponentJSON.object(["id":.string("todoist"),"origin":approval["origin"]!])
        var account = ComponentAccountAccess(pairedCallbacks:true,profiles:[approval],availability:"available")
        #expect(account.profile(entry:"todoist",choice:choice,standard:false) == approval)
        account.availability = "withdrawn"
        #expect(account.profile(entry:"todoist",choice:choice,standard:false) == nil)
        let response = approval.updating("authorization",.string("https://login.example/authorize?scope=data:read"))
            .updating("externalScopes",.array([.string("data:read")]))
        #expect(allowed(approval,response,["read"]))
        #expect(!allowed(approval,response,["read","add"]))
        #expect(!allowed(approval,response,["read","read"]))
        #expect(!allowed(approval,response,["other"]))
        #expect(!allowed(approval,response.updating("scopeMap",nil),["read"]))
        #expect(!allowed(approval,response.updating("externalScopes",approval["externalScopes"]),["read"]))
        for suffix in ["&scope=data:read","&%73cope=task:add","%20task:add","&resource=https://other.example"] {
            #expect(!allowed(approval,response.updating("authorization",.string(response.text("authorization") + suffix)),["read"]))
        }
        let linear = signed("linear").updating("scopeSeparator",.string(","))
        let comma = linear.updating("authorization",.string("https://login.example/authorize?scope=task:add,data:read"))
        #expect(allowed(linear,comma,["read","add"]))
    }

    @Test func dedicatedProviderPinsRequiredPermissionsAndIdentity() {
        for (id, family) in [("googlecalendar","google"),("mstodo","microsoft")] {
            let profile = profile(id).updating("ecosystem",.string(family))
                .updating("requiredScopes",.array([.string("openid")]))
                .updating("externalScopes",.array([.string("data:read"),.string("task:add"),.string("openid")]))
            let receipt = profile.updating("externalScopes",.array([.string("openid"),.string("data:read")]))
                .updating("authorization",.string("https://login.example/authorize?scope=data:read%20openid"))
            #expect(allowed(profile,receipt,["read"]))
            #expect(!allowed(profile,receipt.updating("verifiesIdentity",.bool(false)),["read"]))
            #expect(!allowed(profile,receipt.updating("requiredScopes",nil),["read"]))
            #expect(!allowed(profile,receipt.updating("authorization",.string("https://login.example/authorize?scope=data:read")),["read"]))
            #expect(ReviewedAccountConsent(profile.updating("ecosystem",.string("other"))) == nil)
        }
    }

    @Test func mcpTenantAndCallbackRemainBound() async throws {
        let issuer = "https://house.example:8123/tenant"
        let resource = issuer + "/api/mcp/assist"
        let approval = profile("homeassistant").updating("mcp",.bool(true)).updating("issuer",.string(issuer))
            .updating("resource",.string(resource)).updating("authorizationURL",.string(issuer + "/auth/authorize"))
        let destination = issuer + "/auth/authorize?scope=data:read&resource=" + resource
        let reply = approval.updating("authorization",.string(destination)).updating("externalScopes",.array([.string("data:read")]))
        #expect(allowed(approval,reply,["read"]))
        #expect(!allowed(approval,reply.updating("resource",.string(issuer)),["read"]))
        #expect(!allowed(approval,reply.updating("authorization",.string(destination + "/other")),["read"]))
        let path = "/oauth/homeassistant"
        let listener = try await OAuthLoopbackReceiver(.component,timeout:.seconds(10))
        defer { listener.close() }
        let tail = "&response_type=code&client_id=demo&code_challenge_method=S256&code_challenge=" +
            String(repeating:"x",count:43) + "&state=" + String(repeating:"a",count:32) +
            "&redirect_uri=http://127.0.0.1:\(listener.port)" + path
        let url = try #require(URL(string:destination + tail))
        #expect(throws:OAuthLoopbackReceiver.Failure.self) {
            try listener.arm(authorizationURL:url,callbackPath:path,issuer:issuer)
        }
        #expect(throws:OAuthLoopbackReceiver.Failure.self) {
            try listener.arm(authorizationURL:url,callbackPath:path,issuer:issuer,reviewedMCP:resource + "/wrong")
        }
        try listener.arm(authorizationURL:url,callbackPath:path,issuer:issuer,reviewedMCP:resource)
    }
}
