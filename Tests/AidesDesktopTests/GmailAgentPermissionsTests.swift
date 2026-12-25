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
        for accepted in [base, base + ["mail.draft"], base + sending,
                         base + sending + ["mail.body"], all, Agent.scopes] {
            let result = fields(accepted)
            #expect(result?["scopes"] == .array(accepted.map(ComponentJSON.string)))
            #expect(result?["method"] == .string("oauth"))
            #expect(result?["endpoint"] == nil && result?["secret"] == nil)
        }
        for key in all {
            #expect(fields(all.filter { $0 != key }) == nil, "Missing \(key)")
        }
        #expect(!Agent.scopes.contains("mail.cloud"))
        #expect(fields(["mail.agent","mail.list","mail.cloud"],host:Agent.scopes + ["mail.cloud"]) == nil)
        #expect(fields(base + ["mail.cloud"],host:Agent.scopes + ["mail.cloud"]) == nil)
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

extension GmailAgentPermissionsTests {
    private func account(_ grants: [String]) -> ComponentJSON {
        .object(["id": .string("account"), "installation": .string("install"), "method": .string("oauth"),
                 "origin": .string(Agent.origin), "entry": .string(Agent.entry), "declaration": .string(Agent.entry),
                 "scopes": .array(grants.map(ComponentJSON.string))])
    }

    private func route(_ id: String, _ action: String) -> ComponentJSON {
        .object(["id": .string(id), "connection": .string("gmailagent"), "availability": .array([.string("agent")]),
                 "effects": .array([.string(action == "send" ? "create" : action), .string("outbound")]),
                 "execution": .object(["adapter": .string("host"), "version": .number(1), "capability": .string("service"),
                                       "action": .string(action), "profile": .object(["id": .string("gmailagent")])])])
    }

    private func connector(_ operations: [ComponentJSON]) -> ComponentJSON {
        .object(["connections": .array([choice]), "operations": .array(operations)])
    }

    private func check(_ package: ComponentJSON) {
        func allowed(_ scopes: [String]) -> Set<String> {
            Agent.permitted(package, account: account(scopes), installation: "install")
        }
        #expect(allowed(base) == ["find"])
        #expect(allowed(base + ["mail.draft"]) == ["find", "draft"])
        #expect(allowed(base + sending) == ["find", "draft", "send"])
        #expect(allowed(base + sending + ["mail.body"]) == ["find", "draft", "send", "reply"])
        #expect(allowed(base + sending + forwarding) == ["find", "draft", "send", "reply", "forward"])
        #expect(allowed(base + sending + ["mail.forward"]).isEmpty)
        #expect(allowed(sending + forwarding).isEmpty)
        #expect(allowed(["mail.agent", "mail.list"] + sending + forwarding).isEmpty)
        #expect(Agent.permitted(package, account: nil, installation: "install").isEmpty)
        #expect(Agent.permitted(package, account: account(Agent.scopes), installation: "copy").isEmpty)
        for (key, value) in [("method", "token"), ("entry", "gmail"), ("declaration", "gmail"),
                             ("origin", "https://gmail.googleapis.com")] {
            let other = account(Agent.scopes).updating(key, .string(value))
            #expect(Agent.permitted(package, account: other, installation: "install").isEmpty)
        }
    }

    @Test func onlyDeclaredHostOperationsCanBeBound() {
        let forward = route("forward", "send")
        let package = connector([route("find", "read"), route("draft", "create"), route("send", "send"),
                                 route("reply", "send"), forward])
        check(package)
        for row in [route("forward", "read"), route("draft", "send"), route("unknown", "send"),
                    forward.updating("connection", .string("gmail")),
                    forward.updating("availability", .array([.string("view")])),
                    forward.updating("effects", .array([.string("read")])),
                    forward.updating("execution", forward["execution"]?.updating("profile", .object(["id": .string("gmail")])))] {
            #expect(Agent.permitted(connector([row]), account: account(Agent.scopes), installation: "install").isEmpty)
        }
        #expect(InboxAccount.authorized(["reply", "forward"], scopes: Agent.scopes).isEmpty)
        for operation in Agent.Operation.allCases {
            let key = operation.title.key
            #expect(L10n.lookup(key, language: .simplifiedChinese) != key)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_GMAIL_AGENT_CONNECTOR"] != nil))
    func packagedEmailConnectorUsesTheExpectedActions() throws {
        let file = try #require(ProcessInfo.processInfo.environment["AIDES_GMAIL_AGENT_CONNECTOR"])
        let data = try Data(contentsOf: URL(fileURLWithPath: file))
        let package = try JSONDecoder().decode(ComponentJSON.self, from: data)
        let expected = Set(Agent.Operation.allCases.map(\.rawValue))
        let actual = Agent.permitted(package, account: account(Agent.scopes), installation: "install")
        #expect(actual == expected)
        let write = package.items("operations").filter { ["find", "draft", "send", "reply", "forward"].contains($0.fieldID) }
        check(package.updating("operations", .array(write)))
    }
}
