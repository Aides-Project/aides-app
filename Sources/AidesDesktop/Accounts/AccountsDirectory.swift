import AidesCore
import Foundation

enum AccountDestination: Hashable {
    case account(UUID)
    case connection(UUID)
    case recover(UUID)
}

struct AccountLocation: Hashable {
    let workspace: UUID
    let destination: AccountDestination
}

struct SystemAccountSource: Decodable, Identifiable {
    let id: UUID
    let device: UUID
    let label: String
    let actions: [String]
    let profile: String
}

struct AccountsSnapshot {
    let directory: WorkspaceAccountDirectory
    let systemSources: [SystemAccountSource]

    init(_ payload: ComponentJSON, workspace: UUID, revision: Int) throws {
        let data = try JSONEncoder().encode(payload)
        let directory = try JSONDecoder().decode(WorkspaceAccountDirectory.self, from: data)
        let connections = directory.accounts.flatMap(\.connections)
        guard workspace == directory.workspaceID, revision == directory.revision,
              Set(directory.accounts.map(\.id)).count == directory.accounts.count,
              Set(connections.map(\.id)).count == connections.count else { throw ServerError.invalidResponse }
        self.directory = directory
        struct Sources: Decodable { let appleSources: [SystemAccountSource]? }
        systemSources = try JSONDecoder().decode(Sources.self, from: data).appleSources ?? []
    }

    func account(at location: AccountLocation) -> WorkspaceAccountSummary? {
        guard location.workspace == directory.workspaceID else { return nil }
        switch location.destination {
        case .account(let id), .recover(let id): return directory.accounts.first { $0.id == id }
        case .connection(let id): return directory.accounts.first { $0.connections.contains { $0.id == id } }
        }
    }

    enum Filter: Hashable {
        case all, uncategorized, category(AccountCategory)

        func matches(_ account: WorkspaceAccountSummary) -> Bool {
            switch self {
            case .all: true
            case .uncategorized: account.category == nil
            case .category(let category): account.category == category
            }
        }
    }

    struct ProviderGroup: Identifiable {
        let id: String
        let accounts: [WorkspaceAccountSummary]
    }

    func groups(_ filter: Filter) -> [ProviderGroup] {
        let groups = Dictionary(grouping: directory.accounts.filter(filter.matches), by: \.provider)
        return groups.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map { provider in
            ProviderGroup(id: provider, accounts: (groups[provider] ?? []).sorted {
                $0.name == $1.name ? $0.id.uuidString < $1.id.uuidString : $0.name.localizedStandardCompare($1.name) == .orderedAscending
            })
        }
    }
}

extension WorkspaceAccountSummary {
    /// Group by installation, never by label, connector name or product ID.
    func connections(in installation: UUID, highlighting selected: UUID? = nil) -> [AccountConnectionSummary] {
        let rows = connections.filter { $0.installation == installation }
        guard let selected, let target = rows.first(where: { $0.id == selected }) else { return rows }
        return [target] + rows.filter { $0.id != selected }
    }

    func selectedConnections(in installation: UUID, ids: Set<UUID>) -> [UUID]? {
        let selected = connections(in: installation).filter { ids.contains($0.id) && $0.status != .disconnected }
        guard !ids.isEmpty, selected.count == ids.count else { return nil }
        return selected.map(\.id)
    }
}

extension ComponentClient {
    enum DirectoryError: Error { case upgradeRequired }

    func loadAccounts(workspace: UUID) async throws -> AccountsSnapshot {
        guard area == nil, !busy else { throw ServerError.invalidResponse }
        let features = try await request("revision")
        guard features["accountDirectory"]?.intValue == 1 else { throw DirectoryError.upgradeRequired }
        if revision == nil || revision != features["revision"]?.intValue {
            await refresh(force: true)
        }
        guard let revision, UUID(uuidString: catalog?.text("workspaceID") ?? "") == workspace else {
            throw ServerError.invalidResponse
        }
        let response = try await request("accounts", ["workspaceID": .string(workspace.uuidString)])
        return try AccountsSnapshot(response, workspace: workspace, revision: revision)
    }
}
