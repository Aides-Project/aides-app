import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct ComponentNotionAccountTests {
    let workspace = "aaaa0000-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
    let declaration = ComponentJSON.object(["id": .string("notion"), "origin": .string("https://api.notion.com")])

    @Test func internalTokenUsesOneFixedServiceAndWorkspace() throws {
        var draft = ComponentAccountDraft(name: "Studio", declaration: "notion", subject: workspace, scopeText: "content.read")
        func fields(_ choices: [ComponentJSON]? = nil, entry: String = "notion") -> ComponentClient.Payload? {
            draft.fields(installation: "install", entry: entry, choices: choices ?? [declaration], replacing: nil)
        }
        let payload = try #require(fields())
        #expect(payload == ["installation": .string("install"), "entry": .string("notion"), "name": .string("Studio"),
            "origin": .string("https://api.notion.com"), "declaration": .string("notion"), "method": .string("token"),
            "subject": .string(workspace), "scopes": .array([.string("content.read")])])
        #expect(fields([declaration.updating("origin", .string("https://other.example"))]) == nil)
        #expect(fields([declaration, declaration]) == nil)
        #expect(fields(entry: "other") == nil)
        for id in ["", "Workspace", workspace.uppercased(), workspace + "/page", workspace.replacingOccurrences(of:"-", with:"")] {
            draft.subject = id
            #expect(fields() == nil)
        }
        draft.subject = workspace
        for scopes in ["content.insert", "content.read,content.read", "content.read,*", "content.read,mail.list"] {
            draft.scopeText = scopes
            #expect(fields() == nil)
        }
        draft.scopeText = "content.read,content.update,content.insert"
        #expect(fields() != nil)
        for method in ["oauth","appPassword"] {
            draft.method = method
            #expect(fields() == nil)
        }
        draft.method = "token"
        draft.privateNetwork = true
        #expect(fields() == nil)
        draft.privateNetwork = false
        draft.endpoint = "https://api.notion.com/v1"
        #expect(fields() == nil)
        #expect(NotionConnection.validToken("synthetic-test"))
        for secret in ["", "two words", "test\n", String(repeating: "z", count: 32769)] {
            #expect(!NotionConnection.validToken(secret))
        }
    }

    @Test func replacementOnlyNarrowsTheSelectedGrant() {
        let account = ComponentJSON.object(["id": .string("grant"), "installation": .string("install"),
            "entry": .string("notion"), "origin": .string("https://api.notion.com"), "method": .string("token"),
            "declaration": .string("notion"), "scopes": .array([.string("content.read"),.string("content.insert")])])
        var draft = ComponentAccountDraft(scopeText: "content.read")
        func replacement(_ row: ComponentJSON) -> ComponentClient.Payload? {
            draft.fields(installation: "install", entry:"notion", choices: [declaration], replacing: row)
        }
        #expect(replacement(account) == ["connection": .string("grant"), "scopes": .array([.string("content.read")])])
        for key in ["installation", "entry", "method", "origin", "declaration"] {
            #expect(replacement(account.updating(key, .string("wrong"))) == nil)
        }
        for scopeText in ["content.insert", "content.read,content.update", "content.read,content.read"] {
            draft.scopeText = scopeText
            #expect(replacement(account) == nil)
        }
    }

    @Test func accountPermissionsAreLocalized() throws {
        let suite = "aides.notion." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let local = DesktopLocalization(preferences: prefs)
        DesktopLocalization.$shared.withValue(local) {
            for scope in NotionConnection.permissions {
                local.language = .english
                let english = NotionConnection.label(scope)
                local.language = .simplifiedChinese
                #expect(NotionConnection.label(scope) != english && english != scope)
            }
        }
    }
}
