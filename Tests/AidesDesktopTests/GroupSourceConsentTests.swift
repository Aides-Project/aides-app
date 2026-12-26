import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct GroupSourceConsentTests {
    private typealias JSON = ComponentJSON

    private func google(_ id: String, origin: String, scope: String, permission: String) -> JSON {
        let remote = JSON.string("https://www.googleapis.com/auth/" + permission)
        return .object(["id": .string(id), "origin": .string(origin), "declaration": .string(id),
            "ecosystem": .string("google"), "issuer": .string("https://accounts.google.com"),
            "authorizationURL": .string("https://accounts.google.com/o/oauth2/v2/auth"),
            "callbackPath": .string("/oauth/" + id), "verifiesIdentity": .bool(true),
            "scopes": .array([.string(scope)]), "externalScopes": .array([remote, .string("openid")]),
            "scopeMap": .object([scope: remote]), "requiredScopes": .array([.string("openid")])])
    }

    @Test func eachGoogleProductPinsItsOwnScopesAndRequiresFreshConsent() throws {
        for (entry, host, permission) in [
            ("ga4", "analyticsdata", "analytics.readonly"), ("ga4agent", "analyticsdata", "analytics.readonly"),
            ("searchconsole", "www", "webmasters.readonly"), ("searchconsoleagent", "www", "webmasters.readonly"),
            ("blogger", "www", "blogger.readonly")
        ] {
            let profile = google(entry, origin: "https://" + host + ".googleapis.com", scope: "read", permission: permission)
            let grant = try #require(ReviewedAccountConsent(profile))
            let selected = JSON.array([.string("read")])
            let query = [URLQueryItem(name: "scope", value: "openid https://www.googleapis.com/auth/" + permission),
                         URLQueryItem(name: "include_granted_scopes", value: "false"),
                         URLQueryItem(name: "prompt", value: "select_account consent"),
                         URLQueryItem(name: "access_type", value: "offline")]
            #expect(grant.verifies(profile: profile, response: profile, selected: selected, query: query))
            #expect(!grant.verifies(profile: profile, response: profile, selected: selected, query: Array(query.dropLast())))
            #expect(!grant.verifies(profile: profile, response: profile, selected: selected,
                                    query: query + [URLQueryItem(name: "include_granted_scopes", value: "true")]))
            #expect(ReviewedAccountConsent(profile.updating("issuer", .string("https://other.example"))) == nil)
            #expect(ReviewedAccountConsent(google(entry, origin: profile.text("origin"), scope: "read", permission: "drive")) == nil)
        }
    }

    @Test func healthConsentIsVisibleScopedAndNeverPartOfTheWireGrant() throws {
        let id = "googlehealth"
        let profile = google(id, origin: "https://health.googleapis.com", scope: "sleep", permission: "googlehealth.sleep.readonly")
        let choice = JSON.object(["id": .string(id), "origin": profile["origin"]!])
        var draft = ComponentAccountDraft(name: "Personal", declaration: id, method: "oauth", scopeText: "sleep")
        func fields() -> [String:JSON]? {
            draft.serviceFields(installation: "fixture", entry: id, choices: [choice], replacing: nil,
                                manualScopes: [], profile: profile)
        }
        #expect(fields() == nil)
        draft.healthDisplayConsent = true
        let grant = try #require(fields())
        #expect(grant["scopes"] == .array([.string("sleep")]))
        #expect(grant["healthDisplayConsent"] == nil)
        draft.scopeText = "sleep, weight"
        #expect(!draft.healthDisplayConsent)
        #expect(fields() == nil)
        let status = JSON.object(["denied": .bool(true), "healthNotLinked": .bool(true)])
        #expect(ExternalServiceState.refusal(status, profile: profile) == .healthNotLinked)
        #expect(ExternalServiceState.refusal(status, profile: profile.updating("id", .string("ga4"))) == nil)
        #expect(ExternalServiceState.refusal(status.updating("denied", .bool(false)), profile: profile) == nil)
        #expect(ExternalServiceState.notice(.object(["status": .string("healthNotLinked")])) == nil)
    }

    @Test func unreviewedRelayCannotOfferASecretFallbackOrSubstituteIssuer() {
        for product in ReviewedRelay.Product.allCases {
            let id = product.rawValue
            let profile = google(id, origin: product.origin, scope: "read", permission: "fake")
                .updating("ecosystem", .string("relay")).updating("clientID", .string("other-workspace"))
            #expect(ReviewedAccountConsent.family(id) == "relay")
            #expect(ReviewedAccountConsent(profile) == nil)
            let choice = JSON.object(["id": .string(id), "origin": .string(product.origin)])
            let draft = ComponentAccountDraft(name: "Test", declaration: id, subject: "typed", scopeText: "read")
            #expect(draft.browserRequired(entry: id, choices: [choice]))
            #expect(draft.serviceFields(installation: "fixture", entry: id, choices: [choice], replacing: nil, manualScopes: ["read"], profile: nil) == nil)
        }
    }

    @Test func manualBotPermissionsRequireAnExplicitNumericBotAndReceiptScope() throws {
        for id in ["discord", "telegram"] {
            let source = try #require(ComponentServiceSource.source(id))
            var draft = ComponentAccountDraft(name: "Alerts", scopeText: "bot.send")
            draft.prepareService(source)
            #expect(draft.subject.isEmpty)
            #expect(draft.missingServiceScopes(id) == ["bot.receive"])
            let choice = JSON.object(["id": .string(id), "origin": .string(source.origin)])
            func grant() -> [String:JSON]? {
                draft.serviceFields(installation: "fixture", entry: id, choices: [choice], replacing: nil,
                                    manualScopes: ["bot.receive", "bot.send"], profile: nil)
            }
            draft.subject = "12345"
            #expect(grant() == nil)
            draft.scopeText = "bot.receive"
            #expect(grant()?["subject"] == .string("12345"))
            draft.subject = "@username"
            #expect(grant() == nil)
        }
    }

    @Test func nextcloudCannotUseTheManualPasswordForm() throws {
        for id in ["nextcloud", "carddav", "caldav"] {
            let source = try #require(ComponentServiceSource.source(id))
            var draft = ComponentAccountDraft(name: "Desk", subject: "test", scopeText: "read", endpoint: "https://cloud.example")
            draft.prepareService(source)
            let choice = JSON.object(["id": .string(id), "origin": .string(source.origin)])
            #expect(draft.serviceFields(installation: "fixture", entry: id, choices: [choice], replacing: nil,
                                        manualScopes: ["read"], profile: nil) == nil)
        }
    }
}
