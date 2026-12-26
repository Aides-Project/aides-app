import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct GroupSourceSignInTests {
    private typealias JSON = ComponentJSON
    private let site = "https://social.example.org"
    private let scopeMap = ["profile":"profile","timeline":"read:statuses","bookmarks":"read:bookmarks",
                            "save":"write:bookmarks","publish":"write:statuses"]
    private var template: JSON {
        .object(["id": .string("mastodon"), "declaration": .string("mastodon"),
                 "origin": .string("https://mastodon.invalid"), "callbackPath": .string("/oauth/mastodon"),
                 "authorizationURL": .string("https://mastodon.invalid/oauth/authorize"),
                 "verifiesIdentity": .bool(true), "mastodon": .bool(true),
                 "scopeMap": .object(scopeMap.mapValues(JSON.string)), "requiredScopes": .array([.string("profile")]),
                 "scopes": .array(scopeMap.keys.sorted().map(JSON.string)),
                 "externalScopes": .array(scopeMap.values.sorted().map(JSON.string))])
    }

    @Test func dynamicRegistrationRequiresPublicInstanceAndExplicitScopeChoices() throws {
        let source = try #require(ComponentServiceSource.source("mastodon"))
        var draft = ComponentAccountDraft(name:"Social", scopeText:"profile", endpoint:site)
        draft.prepareService(source)
        func fields() -> [String:JSON]? {
            draft.serviceFields(installation:"fixture", entry:"mastodon",
                                choices:[template], replacing:nil, manualScopes:[], profile:template)
        }
        #expect(fields()?["subject"] == .string("oauth"))
        #expect(fields()?["endpoint"] == .string(site))
        draft.privateNetwork = true
        #expect(fields() == nil)
        draft.privateNetwork = false
        draft.scopeText = "profile,save"
        #expect(fields() == nil)
        draft.scopeText = "profile,save,timeline"
        #expect(fields() != nil)
        for address in [site + "/", site + ":", site + ":443", site + "/oauth", site + "#a", site + "?x", site + " ",
                        "https://SOCIAL.example.org", "https://u@social.example.org", "https://127.0.0.1",
                        "https://social.local", "https://mastodon.invalid", "http://social.example.org", ""] {
            draft.endpoint = address
            #expect(fields() == nil)
        }
        #expect(ReviewedAccountConsent(template.updating("mastodon", nil)) == nil)
        #expect(ReviewedAccountConsent(template.updating("issuer", .string(site))) == nil)
        #expect(ReviewedAccountConsent(template.updating("requiredScopes", .array([]))) == nil)
        #expect(ReviewedAccountConsent(template.updating("authorizationURL", .string(site + "/oauth/authorize"))) == nil)
    }

    @Test func browserMustMatchThisInstanceAndOnlyTheReviewedGrant() throws {
        let selected = JSON.array([.string("profile")])
        let destination = site + "/oauth/authorize"
        let url = destination + "?client_id=abc&response_type=code&state=123&redirect_uri=http://127.0.0.1:1234/oauth/mastodon&scope=profile&code_challenge=123&code_challenge_method=S256"
        let receipt = template.updating("authorizationURL",.string(destination))
            .updating("externalScopes",selected).updating("authorization",.string(url))
        func verify(_ result: JSON, _ instance: String? = nil) -> Bool {
            (try? ComponentAccountAccess.verifiedAuthorization(result, profile:template,
                selected:selected, mastodonEndpoint:instance)) != nil
        }
        #expect(verify(receipt,site))
        #expect(!verify(receipt))
        #expect(!verify(receipt,"https://other.example.org"))
        #expect(!verify(receipt.updating("authorizationURL",template["authorizationURL"]),site))
        #expect(!verify(receipt.updating("externalScopes",template["externalScopes"]),site))
        #expect(!verify(receipt.updating("issuer",.string(site)),site))
        for change in [url + "&scope=profile", url + "&extra=yes", url.replacingOccurrences(of:"profile",with:"profile%20write:statuses"),
                       url.replacingOccurrences(of:"S256",with:"plain"), url.replacingOccurrences(of:site,with:site + ":443"),
                       url.replacingOccurrences(of:site,with:"https://other.example.org")] {
            #expect(!verify(receipt.updating("authorization",.string(change)),site))
        }
    }

    @Test func hubSpotRequiresReadOnlyMCPAndTheReviewedIssuerPath() {
        let service = JSON.string("https://mcp.hubspot.com")
        let issuer = "https://gateway.example.org/oauth/v1/testing/hubspot/3"
        let profile = JSON.object(["id":.string("hubspot"), "declaration":.string("hubspot"), "origin":service,
             "callbackPath":.string("/oauth/hubspot"), "verifiesIdentity":.bool(true), "mcp":.bool(true),
             "resource":service, "issuer":.string(issuer), "authorizationURL":.string(issuer + "/authorize"),
             "scopeMap":.object(["read":.string("read")]), "scopes":.array([.string("read")]), "externalScopes":.array([.string("read")])])
        #expect(ReviewedAccountConsent(profile) != nil)
        #expect(ReviewedAccountConsent(profile.updating("resource",.string("https://other.example.org"))) == nil)
        #expect(ReviewedAccountConsent(profile.updating("mcp",nil)) == nil)
        #expect(ReviewedAccountConsent(profile.updating("authorizationURL",.string("https://other.example.org"))) == nil)
    }

    @Test func noWriteDefaultAndMissingPrerequisitesAreVisible() {
        for id in ["trello","miro","blogger","jira"] {
            #expect(GroupSourceConsent.initialScope(id, offered:["read","write"]) == "read")
            #expect(GroupSourceConsent.initialScope(id, offered:["write"]) == nil)
            #expect(ComponentAccountDraft(scopeText:"write").missingServiceScopes(id) == ["read"])
        }
        #expect(GroupSourceConsent.initialScope("mastodon", offered:["profile","publish"]) == "profile")
        #expect(ComponentAccountDraft(scopeText:"publish").missingServiceScopes("mastodon") == ["profile"])
        #expect(ComponentAccountDraft(scopeText:"read").missingServiceScopes("confluence") == ["space","tree"])
        for id in ["feishu","lark"] {
            #expect(ComponentAccountDraft(scopeText:"base.create,docs.write").missingServiceScopes(id) ==
                    ["base.read","docs.read","folder.read"])
        }
    }
}
