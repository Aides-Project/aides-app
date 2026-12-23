import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentAccountAccessTests {
    private let choice = ComponentJSON.object(["id":.string("atlas"),"origin":.string("https://atlas.example")])
    private var profile: ComponentJSON {
        .object(["id":choice["id"]!,"origin":choice["origin"]!,"declaration":choice["id"]!,
            "standard":.bool(true),"externalScopes":.array([.string("items.read")]),"profileEpoch":.number(1),"semanticDigest":.string("fixture"),"issuer":.string("https://login.example"),
            "authorizationURL":.string("https://login.example/authorize"),"callbackPath":.string("/oauth/atlas"),
            "scopes":.array([.string("read")]),"name":.string("Atlas"),"nameZh":.string("图册")])
    }

    @Test func standardFormDoesNotAcceptTypedIdentityOrManualCredentials() throws {
        let connector = ComponentJSON.object(["operations":.array([.object(["execution":.object([
            "profile":.object(["id":.string("oauth.atlas")])])])])])
        #expect(ComponentAccountAccess.requiresStandardProfile(connector))
        #expect(!ComponentAccountAccess.requiresStandardProfile(nil))
        var draft = ComponentAccountDraft(name:"Workspace",declaration:"atlas",method:"oauth",scopeText:"read")
        func fields() -> ComponentClient.Payload? {
            draft.fields(installation:"install",entry:"atlas",choices:[choice],replacing:nil,
                         allowedOAuthScopes:["read"],standard:true)
        }
        let payload = try #require(fields())
        #expect(payload["subject"] == .string("oauth"))
        #expect(payload["secret"] == nil && payload["endpoint"] == nil)
        draft.subject = "impersonate"
        #expect(fields() == nil)
        draft.subject = ""
        draft.method = "token"
        #expect(fields() == nil)
        draft.method = "oauth"
        draft.scopeText = "write"
        #expect(fields() == nil)
    }

    @Test func serviceNamesFallbackAndDestinationPins() throws {
        let access = ComponentAccountAccess(pairedCallbacks:true,profiles:[profile],reservedOrigins:["https://atlas.example"],reservedIDs:["atlas"])
        #expect(access.reserves("https://ATLAS.example.:8443/other"))
        #expect(!access.reserves("https://atlas.example.evil.test"))
        #expect(access.reserves("https://other.example",entry:"Atlas"))
        #expect(access.reserves("https://other.example",declaration:"ATLAS"))
        #expect(ComponentAccountAccess.title(profile,language:.simplifiedChinese) == "图册")
        #expect(ComponentAccountAccess.title(profile,language:.english) == "Atlas")
        #expect(ComponentAccountAccess.title(profile.updating("nameZh",nil),language:.simplifiedChinese) == "Atlas")
        #expect(access.profile(entry:"atlas",choice:choice,standard:true) == profile)
        #expect(access.profile(entry:"alias",choice:choice,standard:true) == nil)
        #expect(access.profile(entry:"atlas",choice:choice,standard:false) == nil)
        let reply = profile.updating("authorization",.string("https://login.example/authorize?response_type=code&scope=items.read"))
        _ = try ComponentAccountAccess.verifiedAuthorization(reply,profile:profile)
        for key in ["callbackPath","issuer","authorizationURL","authorization"] {
            let original = profile
            #expect(throws:ComponentAccountAccess.Failure.self) {
                try ComponentAccountAccess.verifiedAuthorization(reply.updating(key,.string("https://other.example")),profile:original)
            }
        }
    }

    @Test func standardProviderRequiresTheDisplayedExternalScopeExactlyOnce() throws {
        let original = profile
        #expect(ComponentAccountAccess.externalScope(original) == "items.read")
        let endpoint = "https://login.example/authorize?response_type=code"
        for suffix in ["","&scope=","&scope=items.write","&scope=items.read%20items.write",
                       "&scope=items.read+items.write","&scope=items.read&%73cope=items.read"] {
            let response = original.updating("authorization",.string(endpoint + suffix))
            #expect(throws:ComponentAccountAccess.Failure.self) {
                try ComponentAccountAccess.verifiedAuthorization(response,profile:original)
            }
        }
        let valid = original.updating("authorization",.string(endpoint + "&scope=items.read"))
        for scopes: ComponentJSON in [.null,.array([]),.array([.string("items.write")]),
                                       .array([.string("items.read"),.string("items.read")])] {
            #expect(throws:ComponentAccountAccess.Failure.self) {
                try ComponentAccountAccess.verifiedAuthorization(valid.updating("externalScopes",scopes),profile:original)
            }
        }
        let missing = original.updating("externalScopes",nil)
        let access = ComponentAccountAccess(pairedCallbacks:true,profiles:[missing])
        #expect(access.profile(entry:"atlas",choice:choice,standard:true) == nil)
        let special = missing.updating("standard",.bool(false))
        _ = try ComponentAccountAccess.verifiedAuthorization(special.updating("authorization",.string(endpoint)),profile:special)
    }

    @Test func verifiedMailIdentityIsRequestedOnlyForFirstSignInOnCapableHosts() throws {
        let service = ComponentJSON.object(["id":.string("fastmail"),"origin":.string(MailOAuthProvider.fastmail.origin)])
        var draft = ComponentAccountDraft(name:"Work",declaration:"fastmail",method:"oauth",scopeText:"mail.list")
        func submit(_ verifies: Bool) -> ComponentClient.Payload? {
            draft.fields(installation:"install",entry:"fastmail",choices:[service],replacing:nil,
                         allowedOAuthScopes:["mail.list"],verifiesIdentity:verifies)
        }
        #expect(submit(true)?["subject"] == .string("oauth"))
        #expect(submit(false) == nil)
        draft.subject = "expected-existing-account"
        #expect(submit(false)?["subject"] == .string(draft.subject))
        #expect(submit(true) == nil)
        draft.method = "token"
        #expect(submit(true) == nil)
        let original = profile
        let changed = profile.updating("authorization",.string("https://login.example/authorize?response_type=code&scope=items.read"))
            .updating("verifiesIdentity",.bool(true))
        #expect(throws:ComponentAccountAccess.Failure.self) {
            try ComponentAccountAccess.verifiedAuthorization(changed,profile:original)
        }
    }

    @Test func staleOrWithdrawnProfilesCannotStartSignIn() {
        for status in ["expired","invalid","offline","disabled","withdrawn","incompatible","unregistered","unknown"] {
            let access = ComponentAccountAccess(pairedCallbacks:true,profiles:[profile],availability:status)
            #expect(access.profile(entry:"atlas",choice:choice,standard:true) == nil)
        }
        for result in ["offline","rejected"] {
            var access = ComponentAccountAccess(pairedCallbacks:true,profiles:[profile],profileStatus:"available",
                                                availability:"available",refreshStatus:result)
            #expect(access.profile(entry:"atlas",choice:choice,standard:true) == profile)
            access.profileStatus = "expired"
            #expect(access.profile(entry:"atlas",choice:choice,standard:true) == nil)
        }
    }

    @Test func pairedDiscoveryAndLocalLegacyNegotiation() async throws {
        let id = ComponentJSON.string(UUID().uuidString)
        for current in [true,false] {
            for local in [true,false] {
                var requests = [String]()
                let client = ComponentClient(area:nil) { input in
                    let action = input["action"]!.stringValue!
                    requests.append(action)
                    if action == "catalog" {
                        return .object(["revision":.number(3),"workspaceID":id,"installations":.array([])])
                    }
                    if action == "revision" {
                        return .object(["revision":.number(3),"workspaceAccounts":.bool(current)])
                    }
                    #expect(input["workspaceID"] == id)
                    #expect(input["installation"] == (current ? .string("install") : nil))
                    #expect(input["entry"] == (current ? .string("atlas") : nil))
                    return .object(["clientCallback":.bool(current),"profiles":.array([])])
                }
                await client.refresh(force:true)
                func query(_ standard: Bool) async throws -> ComponentAccountAccess {
                    try await ComponentAccountAccess.discover(client:client,installation:"install",entry:"atlas",
                        workspace:id,local:local,standard:standard)
                }
                if current || local {
                    let access = try await query(current)
                    #expect(access.pairedCallbacks == current)
                    #expect(requests == ["catalog","revision","oauthProfiles"])
                } else {
                    await #expect(throws:ComponentAccountAccess.Failure.self) { try await query(false) }
                    #expect(requests == ["catalog","revision"])
                }
                if !current {
                    await #expect(throws:ComponentAccountAccess.Failure.self) { try await query(true) }
                }
            }
        }
    }
}
