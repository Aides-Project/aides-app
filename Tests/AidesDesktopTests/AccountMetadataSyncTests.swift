import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct AccountMetadataSyncTests {
    let workspace = UUID(), account = UUID()

    private func snapshot(_ revision: Int, name: String = "Home", workspaceID: UUID? = nil,
                          id: UUID? = nil, category: AccountCategory? = nil) -> AccountMetadataDraft {
        let row = WorkspaceAccountSummary(id: id ?? account, provider: "Example", name: name, paused: false,
            category: category, expectedExpiry: nil, reminderEnabled: false, connections: [])
        return AccountMetadataDraft(row, workspace: workspaceID ?? workspace, revision: revision)
    }

    @Test func metadataFollowsOnlyTheSameAccountAtNewerRevisions() {
        var fields = AccountMetadataFields(snapshot(5))
        fields.name.value = "本地"
        fields.receive(snapshot(6, category: .work))
        #expect(fields.draft.scope.revision == 6 && fields.draft.name == "本地")
        #expect(fields.draft.category == .work && !fields.conflict)
        for stale in [snapshot(4), snapshot(7, workspaceID: UUID()), snapshot(8, id: UUID())] {
            fields.receive(stale)
            #expect(fields.draft.scope.revision == 6 && fields.draft.category == .work)
        }
        fields.receive(snapshot(9, name: "Peer", category: .personal))
        #expect(fields.conflict && fields.name.value == "本地" && fields.name.latest == "Peer")
        fields.name.keepDraft()
        #expect(!fields.conflict && fields.draft.name == "本地" && fields.draft.category == .personal)
        #expect(fields.draft.scope.revision == 9)
    }

    @Test func escapePreservesSyncedNameOrRestoresThePreviousUnresolvedDraft() {
        var fields = AccountMetadataFields(snapshot(1))
        let clean = fields.name
        fields.name.value = "Temporary"
        fields.receive(snapshot(2, name: "Peer", category: .work))
        fields.revertName(to: clean)
        #expect(!fields.name.dirty && !fields.conflict && fields.name.value == "Peer")
        #expect(fields.draft.category == .work)

        fields.name.value = "Unsaved"
        let draft = fields.name
        fields.name.value = "Replacement"
        fields.receive(snapshot(3, name: "Another", category: .personal))
        fields.revertName(to: draft)
        #expect(fields.name.conflict && fields.name.value == "Unsaved" && fields.name.latest == "Another")
        #expect(fields.draft.category == .personal && fields.draft.scope.revision == 3)
        let unresolved = fields.name
        fields.name.value = "Another"
        #expect(!fields.conflict)
        fields.revertName(to: unresolved)
        #expect(fields.conflict && fields.name.value == "Unsaved")
    }

    @Test func explicitReviewDoesNotRebaseOtherConflictingFields() {
        var fields = AccountMetadataFields(snapshot(1))
        fields.name.value = "Local"
        fields.category.value = .work
        fields.receive(snapshot(2, name: "Synced", category: .education))
        fields.name.useLatest()
        #expect(fields.conflict && fields.draft.name == "Synced")
        fields.category.keepDraft()
        #expect(!fields.conflict && fields.draft.category == .work)
        fields.receive(snapshot(3, name: "Synced", category: .personal))
        #expect(fields.conflict && fields.draft.category == .work)
    }

    @Test func directoryRaceReconcilesOnceAndDenialIsNeverRetried() async throws {
        var version = 3
        var reads = 0
        @MainActor final class Access { var denied = false }
        let access = Access()
        let client = ComponentClient(area: nil) { fields in
            switch fields["action"] {
            case .string("revision"):
                return .object(["revision": .number(Double(version)), "accountDirectory": .number(1)])
            case .string("catalog"):
                return .object(["workspaceID": .string(self.workspace.uuidString), "revision": .number(Double(version)),
                                "installations": .array([])])
            case .string("accounts"):
                reads += 1
                if access.denied { throw ServerError.response(status: 401, message: "Denied") }
                if reads == 1 { version += 1 }
                return .object(["workspaceID": .string(self.workspace.uuidString), "revision": .number(Double(version)),
                                "accounts": .array([])])
            default:
                Issue.record("Settings reconciliation must never write")
                throw ServerError.invalidResponse
            }
        }
        let fresh = try await client.loadSettingsAccounts(workspace: workspace, minimumRevision: 3)
        #expect(fresh.directory.revision == 4 && reads == 2)
        await #expect(throws: ServerError.self) {
            try await client.loadSettingsAccounts(workspace: workspace, minimumRevision: 5)
        }
        #expect(reads == 3)
        access.denied = true
        await #expect(throws: ServerError.self) {
            try await client.loadSettingsAccounts(workspace: workspace, minimumRevision: 4)
        }
        #expect(reads == 4)
    }
}
