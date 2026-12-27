import AidesCore
import Foundation

/// The account sheet is a directory of individual recovery flows. Never send
/// an account-wide credential command, even if there is just one connection.
struct AccountRecoveryTarget: Identifiable {
    let workspace: UUID
    let account: UUID
    var id: AccountLocation { .init(workspace: workspace, destination: .account(account)) }

    enum Availability: Equatable {
        case accountPaused, connectionPaused, missingComponent, unverified, signIn, review, custodyUnavailable
    }

    struct Snapshot {
        let account: WorkspaceAccountSummary
        let revision: Int
        let installations: Set<UUID>
        var accountTitle: String?

        func availability(for row: AccountConnectionSummary) -> Availability {
            guard row.custodyUnavailable != true else { return .custodyUnavailable }
            guard !account.paused else { return .accountPaused }
            guard !row.paused, row.status != .paused else { return .connectionPaused }
            guard installations.contains(row.installation) else { return .missingComponent }
            if account.provider == "Nextcloud", row.isNextcloud { return .signIn }
            guard row.method == "oauth", row.canReauthorize else { return .unverified }
            if row.pendingRecovery {
                return row.status == .active ? .review : .unverified
            }
            return .signIn
        }
    }

    @MainActor func load(using client: ComponentClient) async throws -> Snapshot? {
        let snapshot = try await client.loadAccounts(workspace: workspace)
        guard let selected = snapshot.account(at: id) else { return nil }
        let installations = client.installations.filter(\.canJoinArea).compactMap { UUID(uuidString: $0.fieldID) }
        return Snapshot(account: selected, revision: snapshot.directory.revision, installations: Set(installations),
                        accountTitle: selected.managementLabel(in: snapshot.directory.accounts))
    }
}

extension ComponentClient {
    func reauthorizationImpact(workspace: UUID, revision expected: Int, account: WorkspaceAccountSummary,
                               connection: AccountConnectionSummary) async throws -> ComponentJSON {
        guard area == nil, !busy, revision == expected, UUID(uuidString: catalog?.text("workspaceID") ?? "") == workspace,
              !account.paused, !connection.paused, connection.status != .paused, !connection.pendingRecovery,
              connection.custodyUnavailable != true,
              account.connections.contains(connection),
              installations.contains(where: { $0.canJoinArea && $0.fieldID == connection.installation.uuidString })
        else { throw ServerError.invalidResponse }
        let result = try await request("reauthorizationImpact", [
            "workspaceID": .string(workspace.uuidString), "revision": .number(Double(expected)),
            "connection": .string(connection.id.uuidString)
        ])
        guard revision == expected,
              ["drafts", "remoteReferences", "submissions", "checkpoints", "reviews"].allSatisfy({
                  (result[$0]?.intValue ?? -1) >= 0
              }), result["resourceSelections"].map({ ($0.intValue ?? -1) >= 0 }) ?? true
        else { throw ServerError.invalidResponse }
        return result
    }
}
