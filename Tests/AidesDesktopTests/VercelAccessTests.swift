import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct VercelAccessTests {
    let installation = UUID().uuidString
    let connection = UUID().uuidString
    var scopes: [String] { ["project.read","domains.read","deployments.read","events.read"] }
    var choice: ComponentJSON { .object(["id":.string("vercel"),"origin":.string("https://api.vercel.com")]) }
    var connector: ComponentJSON {
        let operations = ["project","domains","deployments","events","refresh","other"].map { name in
            ComponentJSON.object(["id":.string(name),"connection":.string("vercel"),
                "execution":.object(["adapter":.string("host"),"capability":.string("service"),
                    "action":.string("read"),"profile":.object(["id":.string("vercel")])]),
                "availability":.array([.string(name == "refresh" ? "automation" : "view")])])
        }
        return .object(["operations":.array(operations),"connections":.array([choice])])
    }
    var item: ComponentJSON {
        .object(["id":.string(installation),"source":.string("github"),"official":.bool(true),
            "manifest":.object(["id":.string("vercel")]), "connectors":.object(["vercel":connector])])
    }
    var profile: ComponentJSON {
        choice.updating("declaration",.string("vercel")).updating("verifiesIdentity",.bool(true))
            .updating("callbackPath",.string("/oauth/vercel"))
            .updating("authorizationURL",.string("https://vercel.com/oauth/authorize"))
            .updating("scopes",.array(scopes.map(ComponentJSON.string)))
    }

    @Test func requiresApprovedInstallationAndRunnableReadOperations() {
        func offered(_ rows: [ComponentJSON], status: String? = "available",
                     paired: Bool = true, installation: ComponentJSON? = nil) -> [String] {
            let access = ComponentAccountAccess(pairedCallbacks:paired,profiles:rows,availability:status)
            return VercelAccess.offered(VercelAccess.profile(access,item:installation ?? item),connector:connector)
        }
        #expect(offered([profile]) == scopes)
        for status in [nil,"missingReview","untrustedComponent","offline"] {
            #expect(offered([profile],status:status).isEmpty)
        }
        #expect(offered([]).isEmpty)
        #expect(offered([profile,profile]).isEmpty)
        #expect(offered([profile],paired:false).isEmpty)
        #expect(offered([profile],installation:item.updating("official",.bool(false))).isEmpty)
        for invalid in [profile.updating("callbackPath",.string("/oauth/other")),
                        profile.updating("authorizationURL",.string("https://example.test/oauth")),
                        profile.updating("verifiesIdentity",.bool(false)),profile.updating("standard",.bool(true)),
                        profile.updating("origin",.string("https://example.test"))] {
            #expect(offered([invalid]).isEmpty)
        }
        let project = connector.updating("operations",.array(Array(connector.items("operations").prefix(1))))
        #expect(VercelAccess.offered(profile,connector:project) == ["project.read"])
        for invalid in [["domains.read"],["project.read","events.read"],["project.read","write"],
                        ["project.read","project.read"]] {
            #expect(offered([profile.updating("scopes",.array(invalid.map(ComponentJSON.string)))]).isEmpty)
        }
    }

    @Test func noManualSecretsOrSubjectAndNoScopeEscalation() throws {
        var draft = ComponentAccountDraft(name:"Sample",declaration:"vercel",method:"oauth",scopeText:"project.read")
        func payload(verified: Bool = true, allowed: [String]? = nil) -> [String:ComponentJSON]? {
            draft.fields(installation:installation,entry:"vercel",choices:[choice],replacing:nil,
                         allowedOAuthScopes:allowed ?? scopes,verifiesIdentity:verified)
        }
        let result = try #require(payload())
        #expect(result["subject"] == .string("oauth") && result["secret"] == nil)
        #expect(payload(verified:false) == nil)
        draft.subject = "person"
        #expect(payload() == nil)
        draft.subject = ""
        for value in ["events.read, project.read","domains.read","project.read,write"] {
            draft.scopeText = value
            #expect(payload() == nil)
        }
        draft.scopeText = scopes.joined(separator:", ")
        #expect(payload() != nil)
        #expect(payload(allowed:["project.read"]) == nil)
        for method in ["token","appPassword"] {
            draft.method = method
            #expect(payload() == nil)
        }
    }

    @Test func browserUsesIdentityScopesOnly() throws {
        var url = try #require(URLComponents(string:profile.text("authorizationURL")))
        let parameters = ["client_id":"cl_" + String(repeating:"A",count:32),"state":String(repeating:"s",count:64),
            "scope":"offline_access openid","response_type":"code","prompt":"consent",
            "redirect_uri":"http://127.0.0.1:42231/oauth/vercel","code_challenge_method":"S256",
            "code_challenge":String(repeating:"r",count:43)]
        func authorize(_ params: [String:String], duplicate: Bool = false) throws -> URL {
            url.queryItems = params.map { URLQueryItem(name:$0.key,value:$0.value) }
            if duplicate { url.queryItems?.append(URLQueryItem(name:"scope",value:"openid")) }
            let response = profile.updating("authorization",.string(try #require(url.string)))
            return try ComponentAccountAccess.verifiedAuthorization(response,profile:profile)
        }
        let result = try authorize(parameters)
        #expect(result.host == "vercel.com")
        for key in ["scope","client_id","prompt","code_challenge_method","extra"] {
            var changed = parameters
            changed[key] = "unexpected"
            #expect(throws:ComponentAccountAccess.Failure.self) { try authorize(changed) }
        }
        #expect(throws:ComponentAccountAccess.Failure.self) { try authorize(parameters,duplicate:true) }
    }
}
