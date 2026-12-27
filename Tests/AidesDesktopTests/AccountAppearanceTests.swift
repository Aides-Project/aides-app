#if DEBUG
import AidesCore
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct AccountAppearanceTests {
    @Test func optionsKeepIdentitiesAndDistinguishFilteringFromClearingThePurpose() throws {
        let suite = "aides.test.account-appearance." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let local = DesktopLocalization(preferences: preferences)
        let first = UUID(), second = UUID()
        let picker = ComponentSignInIdentityPicker(
            choices: [.init(id: first, name: "School"), .init(id: second, name: "School")],
            selected: .constant(.existing(second)))
        DesktopLocalization.$shared.withValue(local) {
            for language in [AppLanguage.english, .simplifiedChinese] {
                local.language = language
                let chinese = language == .simplifiedChinese
                let options = picker.options
                #expect(options.map(\.value) == [.undecided, .existing(first), .existing(second), .another])
                #expect(options.first?.title == (chinese ? "选择账户" : "Choose an account"))
                #expect(options.last?.title == (chinese ? "添加其他账户" : "Add another account"))
                #expect(options[1].title == "School (" + first.accountTag + ")")
                #expect(options[2].title == "School (" + second.accountTag + ")")
                #expect(picker.selected == .existing(second))
                let filter = AccountsSnapshot.Filter.options
                let editor = AccountMetadataEditor.purposes
                #expect(filter.first?.value == .all)
                #expect(filter.first?.title == (chinese ? "全部用途" : "All purposes"))
                #expect(filter.last?.value == .uncategorized)
                #expect(filter.last?.title == (chinese ? "未分类" : "Uncategorized"))
                #expect(filter.last?.title == editor.first?.title)
                #expect(editor.map(\.value) == [nil] + AccountCategory.allCases.map(Optional.some))
                #expect(filter.dropFirst().dropLast().map(\.title) == editor.dropFirst().map(\.title))
            }
        }
    }

    @Test func accountNamesKeepUserPunctuationAndOnlyResolveActualCollisions() throws {
        let one = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
        let two = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000002"))
        let picker = ComponentSignInIdentityPicker(
            choices: [.init(id: one, name: "Work"), .init(id: two, name: "Work"),
                      .init(id: UUID(), name: "Home · Family")], selected: .constant(.existing(one)))
        #expect(picker.options[1].title.contains(one.uuidString))
        #expect(picker.options[2].title.contains(two.uuidString))
        #expect(picker.options[3].title == "Home · Family")
    }

    @MainActor private final class CredentialFixture {
        var draft = ComponentAccountDraft(name: "Test", declaration: "cloudflare", scopeText: "zone.read, dns.write")
        var secret = "synthetic-test-value"

        func form(offered: [String]) -> CloudflareAccountForm {
            CloudflareAccountForm(replacing: nil, recovery: false, offered: offered, availability: nil,
                draft: Binding(get: { self.draft }, set: { self.draft = $0 }),
                secret: Binding(get: { self.secret }, set: { self.secret = $0 }))
        }
    }

    @Test func methodSelectionRejectsUnavailableOAuthAndClearsCredentialsOnlyWhenSwitching() {
        let fixture = CredentialFixture()
        let unavailable = fixture.form(offered: [])
        #expect(unavailable.methods.map(\.value) == ["token", "oauth"])
        #expect(unavailable.methods.map(\.disabled) == [false, true])
        unavailable.method.wrappedValue = "oauth"
        #expect(fixture.draft.method == "token")
        #expect(!fixture.secret.isEmpty)
        let available = fixture.form(offered: ["account.read", "zone.read"])
        #expect(available.methods.map(\.disabled) == [false, false])
        available.method.wrappedValue = "token"
        #expect(!fixture.secret.isEmpty)
        #expect(fixture.draft.scopes.contains("dns.write"))
        available.method.wrappedValue = "oauth"
        #expect(fixture.secret.isEmpty)
        #expect(fixture.draft.scopes == ["account.read", "zone.read"])
        #expect(fixture.draft.method == "oauth")
        available.method.wrappedValue = "token"
        #expect(fixture.secret.isEmpty)
        #expect(fixture.draft.scopes == ["zone.read"])
    }
}
#endif
