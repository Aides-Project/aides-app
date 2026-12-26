#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct OAuthTraktGrantTests {
    private func row() throws -> [String:CJ] {
        let file = URL(filePath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"Fixtures/OAuthService/v2/payload.json")
        let sample = try JSONDecoder().decode(CJ.self,from:Data(contentsOf:file))
        var row = try #require(sample["profiles"]?.list.first?.objectValue)
        for key in ["id","entry","declaration"] { row[key] = .string("trakt") }
        row["native"] = .bool(true)
        row["component"] = .string("movies")
        row["repository"] = .string("Aides-Project/comp-movies")
        row["origin"] = .string("https://api.trakt.tv")
        row["issuer"] = .string("https://auth.trakt.tv")
        row["authorizationURL"] = .string("https://auth.trakt.tv/oauth/authorize")
        row["tokenURL"] = .string("https://auth.trakt.tv/oauth/token")
        row["revocationURL"] = .string("https://auth.trakt.tv/oauth/revoke")
        row["callbackType"] = .string("appLink")
        row["callbackPath"] = .string("/oauth/trakt")
        row["apiRoot"] = .string("/users")
        row["identityPath"] = .string("/users/settings")
        row["identityField"] = .string("uuid")
        row["refreshPolicy"] = .string("rotate")
        row["scopes"] = .object(["public":.string("public")])
        row["actions"] = .array([.object([
            "operation":.string("shortlist"),"action":.string("read"),
            "scopes":.array([.string("public")]),"callers":.array([.string("view"),.string("agent")]),
            "uses":.array([.string("display"),.string("localModel")])
        ])])
        return row
    }

    @Test func noFallbackWithoutReviewedLinkAndClient() throws {
        var data = try row()
        let parsed = try OAuthServiceProfile(.object(data))
        #expect(throws:ComponentAdapterError.denied) { try parsed.validateNativeRegistration() }
        TraktAppLink.$fixtureClientID.withValue("wrong") {
            #expect(throws:ComponentAdapterError.denied) { try parsed.validateNativeRegistration() }
        }
        data["callbackType"] = .string("loopback")
        #expect(throws:StorageError.self) { try OAuthServiceProfile(.object(data)) }
        data["callbackType"] = .string("appLink")
        var action = try #require(data["actions"]?.list.first?.objectValue)
        action["uses"] = .array([.string("display"),.string("cloudModel")])
        data["actions"] = .array([.object(action)])
        let cloud = try OAuthServiceProfile(.object(data))
        TraktAppLink.$fixtureClientID.withValue("public-demo") {
            #expect(throws:ComponentAdapterError.denied) { try cloud.validateNativeRegistration() }
        }
    }

    @Test func verifiedAppLinkAndPublicJSONGrant() async throws {
        try await TraktAppLink.$fixtureClientID.withValue("public-demo") {
            let f = OAuthGrantTests.Example()
            let profile = try OAuthServiceProfile(.object(row()))
            let provider = try OAuthProvider.standardAdapter(profile,epoch:1,workspace:f.workspace,installation:f.installation)
            let expiry = ContinuousClock.now + .seconds(45)
            #expect(throws:ComponentAdapterError.invalid) {
                try OAuthCallback(provider:provider,port:48752,expiry:expiry)
            }
            await #expect(throws:ComponentAdapterError.denied) {
                try await OAuthCallback(provider:provider,expiry:expiry)
            }
            let callback = try OAuthCallback(provider:provider,appLink:true,expiry:expiry)
            defer { callback.close() }
            #expect(callback.redirect == "https://aides.dev/oauth/trakt")
            #expect(callback.onClient)
            let encoded = try CJ.encoding(f.account("oauth"))
            var fields = try #require(encoded.objectValue)
            fields["entry"] = .string(profile.entry)
            fields["declaration"] = .string(profile.declaration)
            fields["origin"] = .string(profile.origin)
            fields["permissions"] = .array([.string("public")])
            let pending = try HostAccount.decode(.object(fields))
            try await OAuthGrantTests().fixture(mode:"oauth-trakt") { root,transport in
                let (url,registration) = try await provider.begin(pending,callback:callback,transport:transport)
                let items = try #require(URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems)
                let challenge = OAuthProvider.challenge(callback.verifier)
                let expected = ["client_id":"public-demo","response_type":"code","state":callback.state,
                                "redirect_uri":callback.redirect,"code_challenge":challenge,"code_challenge_method":"S256"]
                #expect(items.count == expected.count)
                #expect(items.allSatisfy { expected[$0.name] == $0.value && $0.value != nil })
                let query = "?state=" + callback.state + "&code=synthetic"
                for prefix in ["/oauth/trakt", "http://127.0.0.1:43827/oauth/trakt","aides://oauth/trakt",
                               "https://aides.dev.invalid/oauth/trakt","https://aides.dev@other.invalid/oauth/trakt",
                               callback.redirect + "/",callback.redirect + "#"] {
                    #expect(throws:ComponentAdapterError.denied) { try callback.consume(prefix + query) }
                }
                let target = callback.redirect + query
                let refusal = callback.redirect + "?state=" + callback.state + "&error=another"
                #expect(throws:ComponentAdapterError.denied) { try callback.consume(refusal) }
                #expect(throws:ComponentAdapterError.denied) { try callback.consume(target + "&code=extra") }
                #expect(throws:ComponentAdapterError.denied) { try callback.consume(target + "&other=1") }
                #expect(try callback.consume(target) == .code("synthetic"))
                #expect(throws:ComponentAdapterError.denied) { try callback.consume(target) }
                try Data(challenge.utf8).write(to:root.appending(path:"challenge"))
                let mode = root.appending(path:"mode")
                try Data("normal".utf8).write(to:mode)
                let first = try await provider.exchange(.code("synthetic",callback),account:pending,
                                                        registration:registration,transport:transport)
                let pin = try #require(first.oauth)
                let subject = try #require(pin.verifiedSubject)
                #expect(subject == "12345678-aaaa-4bbb-bccc-123456789abc")
                fields["subject"] = .string(subject)
                let account = try HostAccount.decode(.object(fields))
                #expect(provider.accepts(first,for:account))
                let old = try #require(first.refresh)
                let fresh = try await provider.exchange(.refresh(old),account:account,registration:pin,transport:transport)
                #expect(fresh.refresh == "refresh-fresh")
                #expect(provider.accepts(fresh,for:account))
                #expect(await provider.withdraw(fresh,for:account,transport:transport) == "accepted")
                #expect(FileManager.default.fileExists(atPath:root.appending(path:"withdrawn").path))
                // Synthetic alternative issuer responses. No vault or live grant.
                for scenario in ["other","excess","reuse"] {
                    try Data(scenario.utf8).write(to:mode)
                    await #expect(throws:ComponentAdapterError.denied) {
                        try await provider.exchange(.refresh(old),account:account,registration:pin,transport:transport)
                    }
                }
            }
        }
    }
}
#endif
