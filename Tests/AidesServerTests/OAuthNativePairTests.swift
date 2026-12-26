#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// Synthetic unsigned parser inputs and disposable, locally anchored TLS peers.
/// No installed profiles, account vault, issuer credentials or internet access.
struct OAuthNativePairTests {
    private func fixture(_ name: String) throws -> [String:CJ] {
        let file = URL(filePath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"Fixtures/OAuthService/" + name)
        let data = try JSONDecoder().decode(CJ.self,from:Data(contentsOf:file))
        return try #require(data["profiles"]?.list.first?.objectValue)
    }

    private func row(_ id: String) throws -> [String:CJ] {
        let air = id == "airtable"
        let issuer = air ? "https://airtable.com" : "https://zoom.us"
        let oauth = issuer + (air ? "/oauth2/v1" : "/oauth")
        let scopes: [String:CJ] = air ? ["schema":.string("schema.bases:read")] :
            ["identity":.string("user:read:user"), "list":.string("meeting:read:list_meetings")]
        var row = try fixture("v2/payload.json")
        for key in ["component","id","entry","declaration"] { row[key] = .string(id) }
        row["repository"] = .string("Aides-Project/comp-" + id)
        row["native"] = .bool(true)
        row["origin"] = .string(air ? "https://api.airtable.com" : "https://api.zoom.us")
        row["issuer"] = .string(issuer)
        row["authorizationURL"] = .string(oauth + "/authorize")
        row["tokenURL"] = .string(oauth + "/token")
        row["revocationURL"] = air ? .null : .string(oauth + "/revoke")
        row["apiRoot"] = .string(air ? "/v0" : "/v2")
        row["identityPath"] = .string(air ? "/v0/meta/whoami" : "/v2/users/me")
        row["callbackPath"] = .string("/oauth/" + id)
        row["refreshPolicy"] = .string("rotate")
        row["scopes"] = .object(scopes)
        row["actions"] = .array([.object([
            "operation":.string(air ? "catalog" : "agenda"), "action":.string("read"),
            "scopes":.array(scopes.keys.sorted().map(CJ.string)),
            "callers":.array([.string("view")]), "uses":.array([.string("display")])
        ])])
        return row
    }

    @Test func explicitManualWithdrawalOnlyForNativeAirtable() throws {
        var air = try row("airtable")
        let approved = try OAuthServiceProfile(.object(air))
        try approved.validateNativeRegistration()
        #expect(approved.revocationURL == nil)
        air.removeValue(forKey:"revocationURL")
        #expect(throws:StorageError.self) { try OAuthServiceProfile(.object(air)) }
        air["revocationURL"] = .string("https://airtable.com/account")
        #expect(throws:StorageError.self) { try OAuthServiceProfile(.object(air)) }
        for var other in try [row("zoom"),fixture("payload.json"),fixture("v2/payload.json")] {
            other["revocationURL"] = .null
            #expect(throws:StorageError.self) { try OAuthServiceProfile(.object(other)) }
        }
    }

    @Test(arguments:["airtable","zoom"])
    func exactRegistration(_ id: String) throws {
        let base = try row(id)
        let original = try OAuthServiceProfile(.object(base))
        try original.validateNativeRegistration()
        for (key,alternate) in ["tokenURL":original.issuer + "/other","refreshPolicy":"retainIfOmitted",
                                "identityPath":original.apiRoot + "/other"] {
            var change = base
            change[key] = .string(alternate)
            let profile = try OAuthServiceProfile(.object(change))
            #expect(throws:ComponentAdapterError.denied) { try profile.validateNativeRegistration() }
        }
        var scopes = try #require(base["scopes"]?.objectValue)
        scopes[id == "airtable" ? "schema" : "identity"] = .string("unexpected")
        var enlarged = base
        enlarged["scopes"] = .object(scopes)
        let changed = try OAuthServiceProfile(.object(enlarged))
        #expect(throws:ComponentAdapterError.denied) { try changed.validateNativeRegistration() }
    }

    @Test(arguments:["airtable","zoom"])
    func publicClientCodeRefreshAndWithdrawal(_ id: String) async throws {
        let profile = try OAuthServiceProfile(.object(row(id)))
        let air = id == "airtable"
        let f = OAuthGrantTests.Example()
        let client = try OAuthProvider.standardAdapter(profile,epoch:1,workspace:f.workspace,installation:f.installation)
        let encoded = try CJ.encoding(f.account("oauth"))
        var fields = try #require(encoded.objectValue)
        fields["entry"] = .string(id)
        fields["declaration"] = .string(id)
        fields["origin"] = .string(profile.origin)
        fields["permissions"] = .array(profile.scopes.keys.sorted().map(CJ.string))
        let pending = try HostAccount.decode(.object(fields))
        let expiry = ContinuousClock.now + .seconds(45)
        if air {
            #expect(throws:ComponentAdapterError.invalid) {
                try OAuthCallback(provider:client,port:48752,expiry:expiry)
            }
        }
        let callback = try OAuthCallback(provider:client,port:air ? 43827 : 48752,expiry:expiry)
        defer { callback.close() }
        try await OAuthGrantTests().fixture(mode:"oauth-native-pair") { root,transport in
            let (url,registration) = try await client.begin(pending,callback:callback,transport:transport)
            let items = try #require(URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems)
            let query = Dictionary(uniqueKeysWithValues:items.map { ($0.name,$0.value ?? "") })
            let challenge = OAuthProvider.challenge(callback.verifier)
            #expect(query["scope"] == profile.scopes.values.sorted().joined(separator:" "))
            #expect(query["code_challenge"] == challenge)
            #expect(query["code_challenge_method"] == "S256")
            #expect(query["client_secret"] == nil)
            #expect(query["redirect_uri"] == callback.redirect)
            #expect(query["state"] == callback.state)
            let target = profile.callbackPath + "?code=synthetic&state=" + callback.state
            #expect(throws:ComponentAdapterError.denied) { try callback.consume(target + "&iss=other") }
            #expect(try callback.consume(target) == .code("synthetic"))
            #expect(throws:ComponentAdapterError.denied) { try callback.consume(target) }
            try Data(challenge.utf8).write(to:root.appending(path:"challenge"))
            let mode = root.appending(path:"mode")
            try Data("normal".utf8).write(to:mode)
            let grant = try await client.exchange(.code("synthetic",callback),account:pending,
                                                  registration:registration,transport:transport)
            let pin = try #require(grant.oauth)
            let subject = try #require(pin.verifiedSubject)
            #expect(subject == (air ? "usr0123456789abcd" : "workspace:zoom-user"))
            let deadline = try #require(pin.refreshExpiresAt)
            let accessEnds = try #require(grant.expiresAt)
            #expect(deadline - accessEnds == (air ? 60 : 90) * 86_400 - 3600)
            fields["subject"] = .string(subject)
            let account = try HostAccount.decode(.object(fields))
            #expect(client.accepts(grant,for:account))
            let previous = try #require(grant.refresh)
            let rotated = try await client.exchange(.refresh(previous),account:account,registration:pin,transport:transport)
            #expect(client.accepts(rotated,for:account))
            #expect(rotated.refresh == "refresh-fresh")
            let receipt = await client.withdraw(rotated,for:account,transport:transport)
            #expect(receipt == (air ? "unsupported" : "accepted"))
            let marker = root.appending(path:"withdrawn")
            #expect(FileManager.default.fileExists(atPath:marker.path) == !air)
            for text in ["","{}",#"{"status":"failure"}"#,#"{"status":"success","error":true}"#] {
                let reply = ServiceResponse(status:200,headers:["content-type":"application/json"],body:Data(text.utf8))
                #expect(!client.acceptsWithdrawal(reply,usedAccess:true))
            }
            // The isolated peer accepts the same synthetic input to model
            // mutually exclusive issuer outcomes without using a vault.
            for scenario in (air ? ["malformed","downgrade","short"] : ["tenant","inactive","space","region"]) {
                try Data(scenario.utf8).write(to:mode)
                await #expect(throws:ComponentAdapterError.denied) {
                    try await client.exchange(.refresh(previous),account:account,registration:pin,transport:transport)
                }
            }
        }
    }
}
#endif
