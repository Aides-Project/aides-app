import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ExternalServiceStateTests {
    typealias State = ExternalServiceState
    typealias Failure = ComponentAccountAccess.Failure

    @Test func disabledProfilesCannotInviteSignInEvenWithStaleMatchingOptions() {
        let choice = ComponentJSON.object(["id": .string("fastmail"), "origin": .string("https://api.fastmail.com")])
        let profile = choice.updating("declaration", choice["id"]).updating("scopes", .array([.string("mail.list")]))
        var host = ComponentAccountAccess(pairedCallbacks: true, profiles: [profile])
        #expect(host.profile(entry: "fastmail", choice: choice, standard: false) == profile)
        for value in ["missingReview", "untrustedComponent", "offline", "unregistered", "withdrawn", "untrusted body"] {
            host.availability = value
            #expect(host.profile(entry: "fastmail", choice: choice, standard: false) == nil)
            let copy = Failure.unavailable(standard: false, status: value)
            #expect(!copy.contains("untrusted body"))
            #expect(!copy.contains("Access token"))
        }
        #expect(Failure.unavailable(standard: false, status: nil) == State.notConfigured.message)
        #expect(Failure.unavailable(standard: false, status: "missingReview") == State.notApproved.message)
        #expect(Failure.unavailable(standard: false, status: "untrustedComponent") != State.notApproved.message)
    }

    @Test func microsoftRefusalsRequireARefusedMicrosoftFlow() {
        for value in [State.adminConsentRequired, .organizationPolicy] {
            let status = ComponentJSON.object(["denied": .bool(true), "entraRefusal": .string(value.rawValue)])
            for id in ["outlook", "onedrive"] {
                let profile = ComponentJSON.object(["id": .string(id)])
                #expect(State.refusal(status, profile: profile) == value)
                #expect(State.refusal(status.updating("denied", .bool(false)), profile: profile) == nil)
                #expect(State.refusal(status.updating("entraRefusal", .string("denied")), profile: profile) == nil)
                #expect(State.refusal(status, profile: profile.updating("standard", .bool(true))) == nil)
                #expect(State.refusal(status, profile: profile.updating("id", .string("gmail"))) == nil)
                #expect(State.refusal(status, profile: nil) == nil)
            }
            #expect(Failure.message(value, browser: true) == value.message)
        }
    }

    @Test func classificationDoesNotParseResponseText() {
        #expect(State.classify(ServerError.response(status: 429, message: "expired")) == .rateLimited)
        #expect(State.classify(ServerError.response(status: 500, message: "unknown")) == nil)
        #expect(State.classify(URLError(.cannotConnectToHost)) == .offline)
        #expect(State.classify(URLError(.serverCertificateUntrusted)) == nil)
        #expect(State.resolve("unknown") == .unknownResult)
        #expect(State.resolve("restricted") == .insufficientPermissions)
        #expect(State.resolve("ok") == nil)
        #expect(State.resolve("empty") == nil)
        #expect(State.resolve("rateLimited plus untrusted data") == nil)
        #expect(Failure.message(ServerError.response(status: 429, message: "expired"), browser: true) == State.rateLimited.message)
    }

    #if DEBUG
    @Test func statesAreDistinctAndLocalizedWithoutChangingPreferences() throws {
        let suite = "aides.external." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let local = DesktopLocalization(preferences: prefs)
        var messages = Set<String>()
        DesktopLocalization.$shared.withValue(local) {
            for language in [AppLanguage.english, .simplifiedChinese] {
                local.language = language
                for state in State.allCases {
                    #expect(State.resolve(state.rawValue) == state)
                    #expect(!state.message.isEmpty && messages.insert(state.message).inserted)
                }
            }
            #expect(L10n.lookup("Synthetic fallback") == "Synthetic fallback")
        }
    }
    #endif
}
