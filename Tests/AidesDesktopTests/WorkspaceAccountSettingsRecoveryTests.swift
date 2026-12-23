import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct WorkspaceAccountSettingsRecoveryTests {
    let target = AccountRecoveryTarget(workspace: UUID(), account: UUID())
    let installation = UUID()

    private func row(_ status: AccountConnectionStatus = .active, install: UUID? = nil,
                     paused: Bool = false, verified: Bool = true, pending: Bool = false,
                     method: String = "oauth") -> AccountConnectionSummary {
        .init(id: UUID(), installation: install ?? installation, component: "Mail", entry: "inbox",
              declaration: "inbox", method: method, name: "School", scopes: ["read"], owner: UUID(),
              paused: paused, status: status, bindings: [], canReauthorize: verified, pendingRecovery: pending)
    }

    private func identity(_ rows: [AccountConnectionSummary], id: UUID? = nil, paused: Bool = false) -> WorkspaceAccountSummary {
        .init(id: id ?? target.account, provider: "Microsoft", name: "University", paused: paused, category: .education,
              expectedExpiry: nil, reminderEnabled: false, connections: rows)
    }

    private func directory(_ accounts: [WorkspaceAccountSummary], revision: Int = 1) throws -> ComponentJSON {
        let value = WorkspaceAccountDirectory(workspaceID: target.workspace, revision: revision, accounts: accounts)
        return try JSONDecoder().decode(ComponentJSON.self, from: JSONEncoder().encode(value))
    }

    private func catalog(revision: Int = 1) -> ComponentJSON {
        .object(["revision": .number(Double(revision)), "workspaceID": .string(target.workspace.uuidString),
                 "installations": .array([.object(["id": .string(installation.uuidString)])])])
    }

    @Test func directoryDoesNotReauthorizeOrFallBackToNames() async throws {
        let other = identity([row()], id: UUID())
        let expired = row(.reauthorizationRequired), active = row()
        let account = identity([expired, active, row(.disconnected), row(pending: true),
            row(.paused), row(paused: true), row(verified: false), row(method: "token"), row(install: UUID())])
        var results = try [directory([other, account]), directory([other, identity([expired, active], paused: true)]),
                           directory([other])]
        let client = ComponentClient(area: nil) { fields in
            switch fields["action"] {
            case .string("revision"): return .object(["revision": .number(1), "accountDirectory": .number(1)])
            case .string("catalog"): return self.catalog()
            case .string("accounts"): return results.removeFirst()
            default: Issue.record("Opening the overview must only load the directory"); throw ServerError.invalidResponse
            }
        }
        let overview = try #require(try await target.load(using: client))
        #expect(overview.account == account)
        #expect(overview.account.connections.map(overview.availability) == [
            .signIn, .signIn, .signIn, .review, .connectionPaused, .connectionPaused,
            .unverified, .unverified, .missingComponent
        ])
        let paused = try #require(try await target.load(using: client))
        #expect(paused.account.connections.map(paused.availability) == [.accountPaused, .accountPaused])
        let removed = try await target.load(using: client)
        #expect(removed == nil)
    }

    @Test func impactChecksOnlyTheChosenConnectionAndRejectsChangedScope() async throws {
        let selected = row(.reauthorizationRequired), sibling = row(), paused = row(.paused), pending = row(pending: true)
        let account = identity([selected, sibling, paused, pending])
        let counts = ComponentJSON.object(["drafts": .number(1), "remoteReferences": .number(0), "submissions": .number(0),
                                           "checkpoints": .number(1), "reviews": .number(0), "resourceSelections": .number(2)])
        var sent = [ComponentClient.Payload]()
        let client = ComponentClient(area: nil) { fields in
            if fields["action"] == .string("catalog") { return self.catalog() }
            sent.append(fields)
            return sent.count == 1 ? counts : counts.updating("reviews", .number(-1))
        }
        await client.refresh()
        for invalid in [row(), paused, pending] {
            await #expect(throws: ServerError.self) {
                try await client.reauthorizationImpact(workspace: self.target.workspace, revision: 1, account: account, connection: invalid)
            }
        }
        for (workspace, revision) in [(UUID(), 1), (target.workspace, 0)] {
            await #expect(throws: ServerError.self) {
                try await client.reauthorizationImpact(workspace: workspace, revision: revision, account: account, connection: selected)
            }
        }
        #expect(sent.isEmpty)
        let impact = try await client.reauthorizationImpact(workspace: target.workspace, revision: 1,
                                                            account: account, connection: selected)
        #expect(impact == counts)
        #expect(sent == [["action": .string("reauthorizationImpact"), "workspaceID": .string(target.workspace.uuidString),
                          "revision": .number(1), "connection": .string(selected.id.uuidString)]])
        await #expect(throws: ServerError.self) {
            try await client.reauthorizationImpact(workspace: self.target.workspace, revision: 1, account: account, connection: sibling)
        }
    }
}
