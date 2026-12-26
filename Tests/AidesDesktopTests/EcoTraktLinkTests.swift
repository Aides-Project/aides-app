import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct EcoTraktLinkTests {
    let state = String(repeating:"a",count:64)
    let endpoint = "https://auth.trakt.tv/oauth/authorize"
    let redirect = "https://aides.dev/oauth/trakt"

    var profile: ComponentJSON {
        .object([
            "id":.string("trakt"), "origin":.string("https://api.trakt.tv"), "declaration":.string("trakt"),
            "name":.string("Trakt"), "standard":.bool(true), "native":.bool(true), "appLink":.bool(true),
            "profileEpoch":.number(2), "minimumCapability":.number(2), "semanticDigest":.string("fixture"),
            "verifiesIdentity":.bool(true), "callbackPath":.string("/oauth/trakt"), "authorizationURL":.string(endpoint),
            "scopeSeparator":.string(" "), "scopes":.array([.string("public")]), "externalScopes":.array([.string("public")]),
            "scopeMap":.object(["public":.string("public")])
        ])
    }

    var authorization: String {
        endpoint + "?response_type=code&client_id=fixture&redirect_uri=" + redirect +
            "&state=" + state + "&code_challenge_method=S256&code_challenge=" + String(repeating:"b",count:43)
    }

    @Test func bilingualRecoveryMessages() {
        let messages = [
            "Trakt sign-in requires an approved app and a verified link to this Mac. Once available, update Aides on this Mac and the workspace host, then reload account options.",
            "This Mac could not start secure Trakt sign-in. Update Aides and retry from the account settings on this Mac.",
            "Trakt sign-in was cancelled. Choose Sign in to start again.",
            "Aides could not verify the Trakt reply. Start a new sign-in on this Mac. Never copy or share the callback link.",
            "View and manage your Trakt watchlist, ratings and viewing history",
            "Aides uses Trakt but is not endorsed or certified by Trakt."
        ]
        for key in messages {
            #expect(L10n.lookup(key,language:.english) == key)
            #expect(L10n.lookup(key,language:.simplifiedChinese) != key)
        }
    }

    @Test func missingApprovalDisablesEvenAnApparentlyValidHost() {
        #expect(ReviewedAccountConsent(profile) == nil)
        #expect(throws:(any Error).self) { try OAuthLoopbackReceiver.Kind.service(profile,entry:"trakt") }
        #expect(throws:(any Error).self) { try OAuthLoopbackReceiver.Kind.service(nil,entry:"trakt") }
        #expect(throws:(any Error).self) { try TraktSignIn(url:URL(string:authorization)!) }
    }

    #if DEBUG
    @Test func reviewedProfileAndExactURLOnly() throws {
        try TraktAppLink.$fixtureClientID.withValue("fixture") {
            #expect(try OAuthLoopbackReceiver.Kind.service(profile,entry:"trakt") == nil)
            let altered: [(String,ComponentJSON?)] = [
                ("appLink",nil), ("appLink",.bool(false)), ("native",.bool(false)),
                ("origin",.string("https://other.example")), ("authorizationURL",.string(endpoint + "/")),
                ("callbackPath",.string("/oauth/other")), ("scopes",.array([.string("admin")]))
            ]
            for (name,value) in altered {
                #expect(ReviewedAccountConsent(profile.updating(name,value)) == nil)
            }
            let modified = [
                authorization + "&state=" + state, authorization + "&client_secret=anything",
                authorization + "&scope=public", authorization + "#", authorization + "&code_verifier=anything",
                authorization.replacingOccurrences(of:"S256",with:"plain"),
                authorization.replacingOccurrences(of:"fixture",with:"other"),
                authorization.replacingOccurrences(of:redirect,with:"http://127.0.0.1:8080/oauth/trakt"),
                authorization.replacingOccurrences(of:redirect,with:"aides://oauth/trakt"),
                authorization.replacingOccurrences(of:endpoint,with:"https://auth.trakt.tv.evil.example/oauth/authorize")
            ]
            for input in modified {
                let url = try #require(URL(string:input))
                #expect(throws:(any Error).self) { try TraktSignIn(url:url) }
            }
            let attempt = try TraktSignIn(url:URL(string:authorization)!)
            let query = "?state=" + state + "&code=synthetic"
            for invalid in [
                "https://aides.dev@evil.example/oauth/trakt" + query, "https://AIDES.dev/oauth/trakt" + query,
                "https://aides.dev:443/oauth/trakt" + query, "https://aides.dev/%6Fauth/trakt" + query,
                redirect + "/" + query, redirect + query + "#fragment", redirect + query + "&error=access_denied",
                redirect + query + "&access_token=value", redirect + query + "&%73tate=" + state,
                redirect + "?code=x&state=other", redirect + "?code=%0D&state=" + state, redirect + "?state=" + state
            ] {
                let url = try #require(URL(string:invalid))
                #expect(throws:TraktSignIn.Failure.invalidReturn) { try attempt.verifiedTarget(url) }
            }
        }
    }

    enum Mode: CaseIterable { case accepted, denied, lostReceipt, cancelled, wrongState, changedWorkspace, droppedPin }

    @Test(arguments:Mode.allCases)
    func initiatingClientDeliversOnlyOneResponse(_ mode: Mode) async throws {
        let workspace = ComponentJSON.string(UUID().uuidString)
        let connection = ComponentJSON.string(UUID().uuidString)
        let flow = ComponentJSON.string(UUID().uuidString)
        let nonce = mode == .wrongState ? "other" : state
        let target = redirect + "?state=" + nonce + (mode == .denied ? "&error=access_denied" : "&code=synthetic")
        let fields: ComponentClient.Payload = ["workspaceID":workspace,"method":.string("oauth"),
            "entry":.string("trakt"),"declaration":.string("trakt"),"origin":.string("https://api.trakt.tv"),
            "subject":.string("oauth"),"scopes":.array([.string("public")])]
        var calls: [String] = []
        var current = true
        let client = ComponentClient(area:nil) { input in
            if input["action"] == .string("catalog") {
                return .object(["workspaceID":workspace,"revision":.number(1),"installations":.array([])])
            }
            #expect(input["action"] == .string("oauthPoll") && input["flow"] == flow)
            if let answer = input["response"] {
                #expect(answer == .string(target))
                calls.append("submit")
                if mode == .lostReceipt { throw URLError(.timedOut) }
                if mode == .denied { return .object(["denied":.bool(true)]) }
            } else {
                if !calls.contains("submit") { return .object(["pending":.bool(true)]) }
                calls.append("lookup")
            }
            return .object(["connection":connection])
        }
        let session = ComponentOAuthSession(current:{ current },begin:{ input in
            calls.append("begin")
            #expect(input["port"] == nil && input["appLink"] == .bool(true))
            #expect(input["semanticDigest"] == .string("fixture") && input["profileEpoch"] == .number(2))
            return profile.updating("flow",flow).updating("authorization",.string(authorization))
                .updating("appLink",mode == .droppedPin ? nil : .bool(true))
        },cancel:{ receipt in
            #expect(receipt == flow)
            calls.append("cancel")
        })
        await client.refresh(force:true)
        try await TraktAppLink.$fixtureClientID.withValue("fixture") {
            try await TraktSignIn.$fixtureBrowser.withValue({ url in
                calls.append("browser")
                #expect(url.absoluteString == authorization)
                if mode == .cancelled { throw TraktSignIn.Failure.cancelled }
                if mode == .changedWorkspace { current = false }
                return URL(string:target)!
            }) {
                do {
                    let accepted = try await client.signIn(fields,at:1,profile:profile,session:session) { _ in
                        Issue.record("An App Link must never open through the generic browser")
                        return false
                    }
                    #expect([Mode.accepted,.denied,.lostReceipt].contains(mode))
                    #expect(accepted == (mode != .denied))
                    #expect(calls == (mode == .lostReceipt ? ["begin","browser","submit","lookup"] : ["begin","browser","submit"]))
                } catch {
                    guard [Mode.cancelled,.changedWorkspace,.wrongState,.droppedPin].contains(mode) else { throw error }
                    #expect(calls == (mode == .droppedPin ? ["begin","cancel"] : ["begin","browser","cancel"]))
                }
            }
        }
    }
    #endif
}
