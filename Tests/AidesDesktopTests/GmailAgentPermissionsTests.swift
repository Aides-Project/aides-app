import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct GmailAgentPermissionsTests {
    typealias Agent = GmailAgentPermissions
    let choice = ComponentJSON.object(["id": .string("gmailagent"), "origin": .string("https://gmailmcp.googleapis.com")])
    let base = ["mail.agent", "mail.list", "mail.local"]
    let sending = ["mail.draft", "mail.send"]
    let forwarding = ["mail.body", "mail.attachment", "mail.forward"]

    @Test func requiresSeparateOAuthProfileAndExplicitPrerequisites() {
        var draft = ComponentAccountDraft(name: "Demo", declaration: "gmailagent", method: "oauth", subject: "demo")
        func fields(_ scopes: [String], choices: [ComponentJSON]? = nil, host: [String] = Agent.scopes) -> [String:ComponentJSON]? {
            draft.scopeText = scopes.joined(separator: ",")
            return draft.fields(installation: "install", entry: "gmailagent", choices: choices ?? [choice],
                                replacing: nil, allowedOAuthScopes: host)
        }
        let all = base + sending + forwarding
        for accepted in [base, ["mail.agent", "mail.list", "mail.cloud"], base + ["mail.draft"], base + sending,
                         base + sending + ["mail.body"], all, Agent.scopes] {
            let result = fields(accepted)
            #expect(result?["scopes"] == .array(accepted.map(ComponentJSON.string)))
            #expect(result?["method"] == .string("oauth"))
            #expect(result?["endpoint"] == nil && result?["secret"] == nil)
        }
        for key in all {
            #expect(fields(all.filter { $0 != key }) == nil, "Missing \(key)")
        }
        #expect(fields(base + ["mail.send"]) == nil)
        #expect(fields(base + ["mail.list"]) == nil)
        #expect(fields(base + ["mail.sync"]) == nil)
        #expect(fields(base, host: []) == nil)
        #expect(fields(all, host: base) == nil)
        #expect(fields(base, choices: [choice, choice]) == nil)
        #expect(fields(base, choices: [choice.updating("origin", .string("https://gmail.googleapis.com"))]) == nil)
        draft.endpoint = "https://gmail.googleapis.com"
        #expect(fields(base) == nil)
        draft.endpoint = ""
        for method in ["token", "appPassword"] {
            draft.method = method
            #expect(fields(base) == nil)
        }
    }

    @Test func switchesDoNotGrantDependenciesOrOtherTransports() {
        var draft = ComponentAccountDraft()
        draft.setMailScope("mail.forward", enabled: true)
        #expect(draft.scopes == ["mail.forward"])
        #expect(!Agent.validSelection(draft.scopes))
        for key in base + sending + forwarding { draft.setMailScope(key, enabled: true) }
        #expect(Agent.validSelection(draft.scopes))
        draft.setMailScope("mail.attachment", enabled: false)
        #expect(!Agent.validSelection(draft.scopes))
        #expect(!draft.scopes.contains("mail.cloud"))
        for profile in ComponentMailProfile.allCases {
            #expect(!profile.allows(profile.permissions + ["mail.forward"]))
        }
    }

    #if DEBUG
    @Test func nativeLabelsUseTheSelectedLanguage() throws {
        let suite = "test.gmail." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let language = DesktopLocalization(preferences: preferences)
        DesktopLocalization.$shared.withValue(language) {
            language.language = .english
            let english = Agent.scopes.map(Agent.label)
            language.language = .simplifiedChinese
            let chinese = Agent.scopes.map(Agent.label)
            for (en, zh) in zip(english, chinese) {
                #expect(!en.hasPrefix("mail."))
                #expect(en != zh)
            }
            #expect(Set(chinese).count == Agent.scopes.count)
            #expect(chinese.contains("复核后转发邮件"))
        }
    }
    #endif
}
