#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor struct GitHubAccountPresentationTests {
    @Test func localizedPermissionsAndErrorsAreActionable() throws {
        let file = try #require(Bundle.module.url(forResource:"GitHubAccount.zh-Hans",withExtension:"json"))
        let entries = try JSONDecoder().decode([String:String].self,from:Data(contentsOf:file))
        let suite = "aides.github.presentation." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName:suite))
        defer { preferences.removePersistentDomain(forName:suite) }
        let local = DesktopLocalization(preferences:preferences)
        local.language = .english
        let labels = DesktopLocalization.$shared.withValue(local) {
            GitHubSignIn.permissions.map(GitHubPermissions.title) +
                [GitHubSignIn.Failure.expired.message,GitHubSignIn.Failure.disabled.message,
                 GitHubSignIn.Failure.rateLimited.message,GitHubSignIn.Failure.invalid.message,
                 GitHubRepositoryDirectory.Failure.limit.message,GitHubRepositoryDirectory.Failure.conflict.message,
                 GitHubRepositoryDirectory.Failure.denied.message,GitHubRepositoryDirectory.Failure.failed.message]
        }
        #expect(Set(labels).count == labels.count)
        for key in labels {
            let localized = try #require(entries[key])
            #expect(!localized.isEmpty && localized != key)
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
