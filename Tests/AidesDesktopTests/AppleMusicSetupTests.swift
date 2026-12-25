#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct AppleMusicSetupTests {
    @Test func sourceMessagesDistinguishBuildFromLibraryAndTargetPermission() throws {
        let suite = "music-source-" + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let strings = DesktopLocalization(preferences: preferences)
        try DesktopLocalization.$shared.withValue(strings) {
            for language in [AppLanguage.english, .simplifiedChinese] {
                strings.language = language
                let english = language == .english
                let discovery = try #require(AppleMusicSetup.message(.unavailable, selecting: false))
                let selection = try #require(AppleMusicSetup.message(.unavailable, selecting: true))
                let denied = try #require(AppleMusicSetup.message(.unauthorized, selecting: true))
                let revoked = try #require(AppleMusicSetup.message(.revoked, selecting: true))
                #expect(discovery.contains(english ? "signed build" : "签名版本"))
                #expect(selection.contains(english ? "Sync Library" : "同步资料库"))
                #expect(denied.contains(english ? "Privacy & Security" : "隐私与安全性"))
                #expect(revoked.contains(english ? "choose the source again" : "重新选择来源"))
                #expect(AppleMusicSetup.requirements.contains(english ? "does not download audio" : "不下载音频"))
                #expect(AppleMusicSetup.message(.locked, selecting: false) == nil)
                #expect(AppleMusicSetup.message(.revoked, selecting: false) == nil)
            }
        }
    }
}
#endif
