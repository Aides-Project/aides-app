import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct WorkspaceAccountEditorTests {
    @Test func onlyTheReviewedConnectionCanReturnFromRecovery() {
        let installation = UUID(), connection = UUID(), sibling = UUID()
        let item = ComponentJSON.object(["id": .string(installation.uuidString)])
        let entry = ComponentJSON.object(["id": .string("mail")])
        let target = AccountConnectTarget(item: item, entry: entry, revision: 8)
        let row = ComponentJSON.object(["id": .string(connection.uuidString), "entry": .string("mail"),
                                        "installation": .string(installation.uuidString), "name": .string("Example")])
        let other = row.updating("id", .string(sibling.uuidString))
        for context in [AccountEditorSession(target: target, recovery: connection),
                        AccountEditorSession(target: target, replacing: row)] {
            #expect(context.matches(row, connection: connection))
            #expect(!context.matches(other, connection: sibling))
            #expect(!context.matches(row, connection: sibling))
            #expect(!context.matches(row.updating("entry", .string("files")), connection: connection))
            #expect(!context.matches(row.updating("installation", .string(UUID().uuidString)), connection: connection))
        }
        let create = AccountEditorSession(target: target)
        #expect(create.matches(other, connection: sibling))
        #expect(!create.matches(row, connection: sibling))
    }

    @Test func draftDetectsAllCredentialConfigurationChanges() {
        let initial = ComponentAccountDraft()
        var draft = initial
        draft.method = "oauth"
        #expect(draft != initial)
        draft = initial
        draft.mailServer.port = "993"
        #expect(draft != initial)
        draft = initial
        draft.privateNetwork = true
        #expect(draft != initial)
        draft = initial
        draft.scopeText = "mail.read"
        #expect(draft != initial)
        draft.scopeText = ""
        #expect(draft == initial)
    }
}

extension WorkspaceAccountEditorTests {
    @Test func recoveryHistoryNeverContainsCredentialFieldsOrUsesAccountNames() {
        let workspace = UUID(), account = UUID()
        let details = AccountLocation(workspace: workspace, destination: .account(account))
        let recovery = AccountLocation(workspace: workspace, destination: .recover(account))
        var history = SettingsHistory(entry: .accounts)
        #expect(history.leave(.account(details), available: { _ in true }) == true)
        #expect(history.leave(.account(recovery), available: { _ in true }) == true)
        #expect(history.accountLocation == recovery)
        history.blocked = true
        #expect(history.target(.back, available: { _ in true }) == nil)
        history.blocked = false
        history.dirty = true
        guard let prior = history.target(.back, available: { _ in true }) else {
            Issue.record("Missing parent account")
            return
        }
        #expect(history.leave(prior, available: { _ in true }) == false)
        #expect(history.leave(prior, discarding: true, available: { _ in true }) == true)
        #expect(history.accountLocation == details)
    }

    @Test func restorationStartsEmptyAndRejectsStaleOrUnverifiedBindings() throws {
        let id = UUID(), area = UUID(), other = UUID()
        let binding = AccountBindingSummary(id: id, area: area, areaName: "Synthetic", enabled: false,
            rules: [], name: "Example", operations: ["read"], ruleNames: [])
        func connection(_ unavailable: Bool = false) -> AccountConnectionSummary {
            .init(id: UUID(), installation: UUID(), component: "Example", entry: "mail", declaration: "mail",
                  method: "oauth", name: "Example", scopes: ["read"], owner: nil, paused: false, status: .active,
                  bindings: [binding], canReauthorize: true, pendingRecovery: true, custodyUnavailable: unavailable)
        }
        let active = connection(), missing = connection(true)
        let row = ComponentJSON.object(["id": .string(id.uuidString), "area": .string(area.uuidString),
                                        "reason": .string("available")])
        let disabled = row.updating("id", .string(other.uuidString)).updating("reason", .string("disabled"))
        let result = ComponentJSON.object(["verified": .bool(true), "choices": .array([row, disabled])])
        let choices = try AccountRestoreSelection(result, connection: active)
        #expect(choices.offered == [id])
        #expect(try choices.fields(for: []) == .array([]))
        #expect(try choices.fields(for: [id]) == .array([.string(id.uuidString)]))
        #expect(throws: ServerError.self) { try choices.fields(for: [id, other]) }
        #expect(throws: ServerError.self) { try AccountRestoreSelection(result, connection: missing) }
        for invalid in [result.updating("choices", .array([row, row])),
                        result.updating("verified", .bool(false)),
                        result.updating("choices", .array([row.updating("area", .string(UUID().uuidString))]))] {
            #expect(throws: ServerError.self) { try AccountRestoreSelection(invalid, connection: active) }
        }
        let account = WorkspaceAccountSummary(id: UUID(), provider: "Example", name: "Test", paused: false,
            category: nil, expectedExpiry: nil, reminderEnabled: false, connections: [missing])
        let snapshot = AccountRecoveryTarget.Snapshot(account: account, revision: 8, installations: [missing.installation])
        #expect(snapshot.availability(for: missing) == .custodyUnavailable)
    }

    @Test func accountLabelsInBothLanguages() {
        for (key, chinese) in [("Back to account", "返回账户详情"), ("Connection ID", "连接 ID"), ("Installation ID", "安装实例 ID")] {
            #expect(L10n.lookup(key, language: .english) == key)
            #expect(L10n.lookup(key, language: .simplifiedChinese) == chinese)
        }
    }
}

extension WorkspaceAccountEditorTests {
    @Test func componentCenterFiltersByInstallationInsteadOfTitle() {
        let first = UUID().uuidString, second = UUID().uuidString
        let row = ComponentJSON.object(["id": .string(UUID().uuidString), "name": .string("Demo"),
                                        "installation": .string(first)])
        let sibling = row.updating("id", .string(UUID().uuidString)).updating("installation", .string(second))
        let list = [row, sibling, row.updating("installation", nil)]
        #expect(ComponentManagedAccounts.scoped(list, to: first) == [row])
        #expect(ComponentManagedAccounts.scoped(list, to: second) == [sibling])
        #expect(ComponentManagedAccounts.scoped(list, to: "").isEmpty)
        #expect(ComponentManagedAccounts.scoped(list, to: UUID().uuidString).isEmpty)
        #expect(ComponentManagedAccounts.scoped(list, to: nil) == list)
    }
}
