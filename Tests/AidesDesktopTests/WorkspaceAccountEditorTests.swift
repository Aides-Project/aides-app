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
