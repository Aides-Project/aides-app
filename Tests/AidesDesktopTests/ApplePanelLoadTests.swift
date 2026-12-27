#if DEBUG
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ApplePanelLoadTests {
    @Test func timeoutAndTransportErrorsDoNotClaimThatAccessWasRevoked() throws {
        let suite = "apple-panel-locale-" + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let settings = DesktopLocalization(preferences: prefs)
        DesktopLocalization.$shared.withValue(settings) {
            for language in [AppLanguage.english, .simplifiedChinese] {
                settings.language = language
                let timedOut = AppleBindingSummary.loadFailure(URLError(.timedOut))
                let offline = AppleBindingSummary.loadFailure(URLError(.networkConnectionLost))
                let denied = AppleBindingSummary.loadFailure(ServerError.response(status: 403, message: "private-test"))
                let invalid = AppleBindingSummary.loadFailure(ServerError.invalidResponse)
                #expect(Set([timedOut, offline, denied, invalid]).count == 4)
                #expect(timedOut.contains(language == .english ? "too long" : "超时"))
                #expect(denied.contains(language == .english ? "access" : "权限"))
                #expect(!denied.contains("private-test"))
            }
        }
    }
}
#endif
