import AidesCore
import Foundation

/// A migration copy is useful only until it would restore superseded access.
/// Read just the IDs, including disconnected recovery records on schema 4.
/// Earlier chat-only migration copies are independent of connector grants.
private struct AccountBackup: Decodable {
    struct Record: Decodable {}
    struct Components: Decodable { let connections: [UUID:Record] }
    struct Accounts: Decodable { let links: [UUID:Record] }
    let workspaceID: UUID?
    let components: Components?
    let accounts: Accounts?

    func references(_ retired: Set<UUID>) -> Bool {
        components?.connections.keys.contains(where:retired.contains) == true ||
            accounts?.links.keys.contains(where:retired.contains) == true
    }
}

extension ServerState {
    /// In the same transaction as the grant change. Never remove a copy
    /// on pause, an interrupted update, or an unrelated workspace edit.
    func expireAccountBackup(after previous: ServerState, in tx: StoreTransaction) throws {
        guard !previous.accounts.links.isEmpty else { return }
        var retired = Set<UUID>()
        for (id,link) in previous.accounts.links {
            let old = previous.components.connections[id], current = components.connections[id]
            if accounts.links[id] == nil || (old != nil && current == nil) ||
                (link.recovery?["row"]?["declaration"] == .string("fastmail") &&
                 link.recovery?["row"]?["subject"] != accounts.links[id]?.recovery?["row"]?["subject"]) ||
                old?["generation"] != current?["generation"] || old?["httpGeneration"] != current?["httpGeneration"] ||
                (link.status == .active && accounts.links[id]?.status == .reauthorizationRequired) {
                retired.insert(id)
            }
        }
        for (id,settings) in previous.components.settings {
            guard let connection = settings["connection"]?.uuid else { continue }
            if components.settings[id]?["connection"]?.uuid != connection { retired.insert(connection) }
        }
        guard !retired.isEmpty,
              try tx.number("SELECT count(*) FROM sqlite_master WHERE type='table' AND name='migration_backup'") == 1,
              let data = try tx.rows("SELECT payload FROM migration_backup WHERE id=1").first,
              let backup = try? AppJSON.decoder().decode(AccountBackup.self,from:data),
              backup.workspaceID == previous.workspaceID, backup.references(retired)
        else { return }
        try tx.write("DROP TABLE migration_backup")
    }
}
