import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct AccountHierarchyTests {
    @Test func accountCodeOnlyDisambiguatesMatchingAliasAndProviderEvenWhenFiltered() {
        func account(_ provider: String, _ purpose: AccountCategory) -> WorkspaceAccountSummary {
            .init(id: UUID(), provider: provider, name: "Emma · R", paused: false, category: purpose,
                  expectedExpiry: nil, reminderEnabled: false, connections: [])
        }
        let first = account("WebDAV", .work), other = account("Nextcloud", .work)
        let second = account("WebDAV", .personal)
        let all = [first, other, second]
        #expect(first.displayName(in: [first, other]) == first.name)
        #expect(other.displayName(in: all) == other.name)
        #expect(first.displayName(in: all) == first.name + " #" + first.id.accountTag)
        #expect(first.managementLabel(in: all) != second.managementLabel(in: all))
        #expect(first.managementLabel(in: all).contains(first.provider))
    }

    @Test func addAccountUsesServiceNamesWithInstallationIdentityOnlyWhenAmbiguous() throws {
        func installation() -> ComponentJSON {
            let entry = ComponentJSON.object(["id": .string("inbox"), "name": .string("Inbox")])
            return .object(["id": .string(UUID().uuidString),
                            "manifest": .object(["id": .string("mail"), "name": .string("Mail"), "connectors": .array([entry])]),
                            "connectors": .object(["inbox": .object(["connections": .array([entry])])])])
        }
        let choices = AccountConnectTarget.targets([installation(), installation()], revision: 7)
        let first = try #require(choices.first)
        let second = try #require(choices.last)
        #expect(first.menuTitle(in: choices) != second.menuTitle(in: choices))
        #expect(!first.menuTitle(in: [first]).contains(String(first.item.fieldID.prefix(8))))
        #expect(!first.menuTitle(in: [first]).contains("\n"))
        #expect(!first.menuTitle(in: choices).contains(" · "))
        #expect(first.revision == 7 && first.item.fieldID != second.item.fieldID)
    }

    @Test func expiredDisconnectedAndPendingGrantsKeepIndependentStatusesAndReviewTargets() {
        func row(_ status: AccountConnectionStatus, pending: Bool = false) -> AccountConnectionSummary {
            .init(id: UUID(), installation: UUID(), component: "Drive", entry: "files", declaration: "files",
                  method: "oauth", name: "Personal", scopes: [], owner: nil, paused: false, status: status,
                  bindings: [], pendingRecovery: pending, credentialIssue: status == .reauthorizationRequired ? .expired : nil)
        }
        let expired = row(.reauthorizationRequired), pending = row(.active, pending: true), retired = row(.disconnected)
        let rows = [expired, pending, retired]
        let account = WorkspaceAccountSummary(id: UUID(), provider: "Drive", name: "Personal", paused: false,
            category: nil, expectedExpiry: nil, reminderEnabled: false, connections: rows)
        #expect(Set(rows.map { $0.reviewLabel(in: rows) }).count == rows.count)
        #expect(expired.displayName(in: [expired]) == expired.name)
        for row in rows { #expect(account.connectionSummary.contains(row.accessLabel)) }
        #expect(!account.connectionSummary.contains(" · "))
    }
}

extension AccountHierarchyTests {
    @Test func retirementNamesOnlyTheReviewedConnectionsAndListsAffectedData() {
        func connection() -> AccountConnectionSummary {
            .init(id: UUID(), installation: UUID(), component: "Mail", entry: "mail", declaration: "account",
                  method: "oauth", name: "Work", scopes: [], owner: nil, paused: false, status: .active, bindings: [])
        }
        let a = connection(), b = connection()
        let owner = WorkspaceAccountSummary(id: UUID(), provider: "Example", name: "School", paused: false,
            category: nil, expectedExpiry: nil, reminderEnabled: false, connections: [a, b])
        let request = AccountRetirementRequest(directory: .init(workspaceID: UUID(), revision: 5, accounts: [owner]),
            account: owner, target: .connection(a.id), remove: true)
        let receipt = AccountActionReceipt(id: UUID(), local: .removed, cleanupPending: false,
            results: [.init(connection: a.id, provider: .unconfirmed)])
        let titles = request.receiptLabels(receipt)
        #expect(titles.connections[a.id]?.contains(a.id.accountTag) == true)
        #expect(titles.account?.contains(owner.name) == true)
        #expect(titles.connections[b.id] == nil)
        let impact = AccountImpact(preview: UUID(), connections: 1, components: ["Mail"], areas: ["Work"],
            resourceSelections: 2, bindings: 2, plans: 0, drafts: 3, remoteReferences: 0, submissions: 0,
            checkpoints: 1, reviews: 5, oauth: 1, manual: 0)
        #expect(impact.cleanupCounts.map(\.count) == [3, 1, 5])
        #expect(impact.cleanupCounts.allSatisfy { !$0.title.contains(" · ") })
    }
}

extension AccountHierarchyTests {
    @Test func receiptNamesSurviveDoneAndCleanupOnlyWithinTheReviewedDisconnect() {
        let workspace = UUID(), account = UUID(), connection = UUID(), installation = UUID(), preview = UUID()
        func directory(_ status: AccountConnectionStatus, alias: String) -> WorkspaceAccountDirectory {
            let link = AccountConnectionSummary(id: connection, installation: installation, component: "OneDrive",
                entry: "files", declaration: "account", method: "oauth", name: "Files", scopes: ["read"],
                owner: nil, paused: false, status: status, bindings: [])
            let owner = WorkspaceAccountSummary(id: account, provider: "Microsoft", name: alias,
                paused: false, category: .work, expectedExpiry: nil, reminderEnabled: false, connections: [link])
            return .init(workspaceID: workspace, revision: status == .active ? 5 : 6, accounts: [owner])
        }
        let initial = directory(.active, alias: "University")
        let request = AccountRetirementRequest(directory: initial, account: initial.accounts[0],
                                               target: .connection(connection), remove: false)
        let result = AccountActionReceipt.Outcome(connection: connection, provider: .unconfirmed)
        let pending = AccountActionReceipt(id: preview, local: .disconnected, cleanupPending: true, results: [result])
        let clean = AccountActionReceipt(id: preview, local: .disconnected, cleanupPending: false, results: [result])
        var titles = AccountReceiptTitles()
        #expect(titles.labels(pending, workspace: workspace).isEmpty)
        titles.record(pending, reviewed: request)
        titles.dismiss(pending)
        let disconnected = directory(.disconnected, alias: "Renamed")
        titles.reconcile([clean], directory: disconnected)
        let names = titles.labels(clean, workspace: workspace)
        #expect(names.account == "University (Microsoft)")
        #expect(names.connections[connection] == "Files (OneDrive)")
        #expect(titles.labels(clean, workspace: UUID()).isEmpty)
        let other = AccountActionReceipt(id: UUID(), local: .disconnected, cleanupPending: false, results: [result])
        #expect(titles.labels(other, workspace: workspace).isEmpty)
        let changed = AccountActionReceipt(id: preview, local: .disconnected, cleanupPending: false,
            results: [result, .init(connection: UUID(), provider: .manual)])
        #expect(titles.labels(changed, workspace: workspace).isEmpty)
        #expect(request.receiptLabels(changed).isEmpty)
        titles.reconcile([clean], directory: directory(.active, alias: "Reconnected"))
        #expect(titles.labels(clean, workspace: workspace).isEmpty)
        titles.record(pending, reviewed: request)
        let removal = AccountRetirementRequest(directory: disconnected, account: disconnected.accounts[0],
                                              target: .connection(connection), remove: true)
        let removed = AccountActionReceipt(id: UUID(), local: .removed, cleanupPending: false, results: [result])
        titles.record(removed, reviewed: removal)
        #expect(titles.labels(clean, workspace: workspace).isEmpty)
        #expect(titles.labels(removed, workspace: workspace).account?.contains("Renamed") == true)
        titles.dismiss(removed)
        #expect(titles.labels(removed, workspace: workspace).isEmpty)
    }
}
