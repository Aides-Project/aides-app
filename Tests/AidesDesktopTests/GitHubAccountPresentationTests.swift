#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor struct GitHubAccountPresentationTests {
    @Test func localizedPermissionsAndErrorsAreActionable() throws {
        let suite = "aides.github.presentation." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName:suite))
        defer { preferences.removePersistentDomain(forName:suite) }
        let local = DesktopLocalization(preferences:preferences)
        func labels(in language: AppLanguage) -> [String] {
            local.language = language
            return DesktopLocalization.$shared.withValue(local) {
                GitHubSignIn.permissions.map(GitHubPermissions.title) +
                    [GitHubSignIn.Failure.expired.message,GitHubSignIn.Failure.disabled.message,
                     GitHubSignIn.Failure.rateLimited.message,GitHubSignIn.Failure.invalid.message,
                     GitHubRepositoryDirectory.Failure.limit.message,GitHubRepositoryDirectory.Failure.conflict.message,
                     GitHubRepositoryDirectory.Failure.denied.message,GitHubRepositoryDirectory.Failure.failed.message]
            }
        }
        let english = labels(in: .english)
        #expect(Set(english).count == english.count)
        for tag in ["zh-Hans", "zh-Hant", "ar", "es", "fr", "ja"] {
            let language = try #require(AppLanguage(rawValue: tag))
            let translated = labels(in: language)
            #expect(Set(translated).count == english.count)
            for (source, localized) in zip(english, translated) {
                #expect(!localized.isEmpty && localized != source, "\(tag) — \(source)")
            }
        }
    }

    /// Exercise the actual native controls offscreen, without storing images,
    /// contacting a provider, creating credentials or initiating device login.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_GITHUB_UI_TEST"] == "1"))
    func nativeAccountControls() async throws {
        let suite = "aides.github.native." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName:suite))
        defer { preferences.removePersistentDomain(forName:suite) }
        let local = DesktopLocalization(preferences:preferences)
        for dark in [false,true] {
            local.language = dark ? .simplifiedChinese : .english
            let type = DesktopTypography(ui:dark ? 20 : 13)
            try await DesktopLocalization.$shared.withValue(local) {
                let root = Form {
                    Section {
                        GitHubPermissions(offered:GitHubSignIn.permissions,scopes:.constant(["pulls.read"]))
                        GitHubTokenNotice()
                        GitHubAuthorizationManagement()
                    }
                }.formStyle(.grouped).frame(width:500,height:540)
                    .environment(\.desktopTypography,type)
                    .environment(\.colorScheme,dark ? .dark : .light)
                    .font(type.uiFont(.body))
                let view = NSHostingView(rootView:root)
                let window = NSWindow(contentRect:NSRect(x:0,y:0,width:500,height:540),styleMask:[.titled],
                                      backing:.buffered,defer:false)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                window.contentView = view
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(for:.milliseconds(120))
                view.layoutSubtreeIfNeeded()
                #expect(!view.subviews.isEmpty)
                #expect(view.fittingSize.width == 500 && view.fittingSize.height == 540)
            }
        }
    }
}
#endif
