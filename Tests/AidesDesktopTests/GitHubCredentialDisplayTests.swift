#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct GitHubCredentialDisplayTests {
    @Test func recoveryShowsTheReviewedNameAndOnlyAddsIdentifiersForCollisions() throws {
        let id = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
        let title = "Work · GitHub"
        let account = ComponentJSON.object(["id": .string(id.uuidString), "name": .string(title)])
        let peer = account.updating("id", .string("00000000-0000-0000-0000-000000000002"))
        #expect(GitHubAccountEditor.recoveryTitle(id, label: nil, peers: []) == id.accountTag)
        #expect(GitHubAccountEditor.recoveryTitle(id, label: nil, peers: [account]) == title)
        #expect(GitHubAccountEditor.recoveryTitle(id, label: title, peers: [account, peer]) ==
                title + " (" + id.uuidString + ")")
        #expect(GitHubAccountEditor.recoveryTitle(id, label: "Alias", peers: [account, peer]) == "Alias")
    }

    @Test func githubDistinguishesApprovalFromConfigurationAndRefusesUnverifiedProfiles() throws {
        let suite = "aides.test.github-availability." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let local = DesktopLocalization(preferences: preferences)
        DesktopLocalization.$shared.withValue(local) {
            for language in [AppLanguage.english, .simplifiedChinese] {
                local.language = language
                @MainActor func message(_ status: String) -> String {
                    GitHubAccountEditor.unavailable(.init(pairedCallbacks: true, profiles: [], availability: status))
                }
                let pending = message("missingReview")
                let missing = message("missing")
                let untrusted = message("untrustedComponent")
                let unverified = message("available")
                #expect(pending == ExternalServiceState.notApproved.message)
                #expect(missing == ExternalServiceState.notConfigured.message)
                #expect(unverified == ComponentAccountAccess.Failure.message(
                    ComponentAccountAccess.Failure.invalidService, browser: true))
                #expect(Set([pending, missing, untrusted, unverified]).count == 4)
            }
        }
    }
}
#endif
