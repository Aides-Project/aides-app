import AidesCore
import Foundation

/// Private to this workspace. None of these records replaces a connector's
/// signed definition, credential envelope or binding as an authorization check.
struct WorkspaceAccounts: Codable, Equatable, Sendable {
    var custody: ServerCustody?
    var identities: [UUID:WorkspaceAccountIdentity] = [:]
    var links: [UUID:WorkspaceConnection] = [:]
}

struct WorkspaceAccountIdentity: Codable, Equatable, Sendable {
    let id: UUID
    var provider: String
    var name: String
    var proof: CJ?
    var paused = false
    var generation = UUID()
    var category: AccountCategory?
    var expectedExpiry: String?
    var reminderEnabled = true
    var reminder: CJ?
}

struct WorkspaceConnection: Codable, Equatable, Sendable {
    var account: UUID
    var paused = false
    var status: AccountConnectionStatus = .active
    // Independent lease epoch. Never changes the key used to read the vault.
    var generation = UUID()
    var recovery: CJ?
    var cleanup: CJ?
    var suspension: CJ?
}

extension ServerState: WorkspaceCommit {
    mutating func prepareWorkspaceCommit() {
        reconcileAccounts()
        pinAccountPrincipal()
        pruneUnownedArtifacts()
        pruneHomeEventLinks()
        reconcileHome(now: .now)
    }

    /// Every registration path (including pre-Accounts clients) is reconciled
    /// inside the same SQLite transaction. Labels and usernames never join rows.
    mutating func reconcileAccounts() {
        guard !accounts.links.isEmpty || !components.connections.isEmpty || !accounts.identities.isEmpty else { return }
        for (id, row) in components.connections where accounts.links[id] == nil {
            let account = UUID()
            let provider = row["origin"]?.stringValue.flatMap { URLComponents(string:$0)?.host } ?? ""
            accounts.identities[account] = WorkspaceAccountIdentity(id:account, provider:provider,
                name:row["name"]?.stringValue ?? provider)
            accounts.links[id] = WorkspaceConnection(account:account)
        }
        var retiredMail = Set<UUID>()
        for (id, link) in accounts.links {
            if let recovery = link.recovery,
               let redacted = AccountRecovery.redactLegacyFastmail(recovery,connection:id,workspace:workspaceID,
                     proof:accounts.identities[link.account]?.proof) {
                accounts.links[id]?.recovery = redacted
                if components.connections[id] == nil { retiredMail.insert(id) }
            }
            guard components.connections[id] == nil else { continue }
            // Removing an installation can also remove a failed credential
            // with no recovery snapshot. Do not leave an unopenable orphan.
            let recovering = link.status == .disconnected || link.status == .reauthorizationRequired
            if !recovering || link.recovery?["row"]?["id"]?.uuid != id {
                accounts.links[id] = nil
            }
        }
        purgeConnectionContent(retiredMail)
        let referenced = Set(accounts.links.values.map(\.account))
        for id in accounts.identities.keys where !referenced.contains(id) {
            accounts.identities[id] = nil
        }
    }

    /// Only for a newly registered connection after checking the provider's
    /// identity proof. This changes grouping, never scopes or existing bindings.
    mutating func linkAccount(_ connection: UUID, to account: UUID) throws {
        guard let identity = accounts.identities[account], identity.id == account, identity.proof != nil, !identity.paused,
              let row = components.connections[connection], row["id"]?.uuid == connection,
              row["workspace"]?.uuid == workspaceID, row["method"] == .string("oauth"),
              !components.settings.values.contains(where: { $0["connection"]?.uuid == connection })
        else { throw ComponentAdapterError.denied }
        if let source = accounts.links[connection] {
            guard !source.paused, source.status == .active, source.recovery == nil,
                  accounts.identities[source.account]?.paused == false
            else { throw ComponentAdapterError.denied }
            if source.account == account { return }
            guard accounts.identities[source.account]?.proof == nil,
                  !accounts.links.contains(where: { $0.key != connection && $0.value.account == source.account })
            else { throw ComponentAdapterError.denied }
            accounts.identities[source.account] = nil
        }
        accounts.links[connection] = WorkspaceConnection(account:account)
    }

    func accountState(_ connection: UUID) -> AccountConnectionStatus {
        guard let link = accounts.links[connection] else {
            return components.connections[connection] == nil ? .disconnected : .active
        }
        guard let identity = accounts.identities[link.account], identity.id == link.account,
              link.status != .disconnected else { return .disconnected }
        if identity.paused || link.paused { return .paused }
        if link.status == .active {
            guard let row = components.connections[connection] else { return .disconnected }
            guard trustsCredential(row) else { return .reauthorizationRequired }
            if let expiry = row["expiresAt"]?.intValue, Double(expiry) <= Date.now.timeIntervalSince1970 {
                return .reauthorizationRequired
            }
        }
        return link.status
    }

    /// A missing link on a migrated workspace must never become a new active
    /// identity. Validate before publishing the state or reconciling the vault.
    func validateAccounts() throws {
        let invalid = StorageError("Invalid workspace account association. The original data was preserved.")
        guard accounts.identities.allSatisfy({ $0.key == $0.value.id }),
              Set(accounts.identities.keys) == Set(accounts.links.values.map(\.account)),
              components.connections.keys.allSatisfy({ accounts.links[$0] != nil })
        else { throw invalid }
        var generations = Set<UUID>()
        for (id, link) in accounts.links {
            guard let row = components.connections[id] ?? link.recovery?["row"], row["id"]?.uuid == id,
                  row["installation"]?.uuid != nil, row["entry"]?.stringValue?.isEmpty == false,
                  row["name"]?.stringValue?.isEmpty == false, row["origin"]?.stringValue?.isEmpty == false,
                  link.status != .active || components.connections[id] != nil
            else { throw invalid }
            if row["generation"] != nil {
                guard let grant = try? HostAccount.decode(row), grant.workspace == workspaceID,
                      grant.id == id, row["httpGeneration"] == nil, generations.insert(grant.generation).inserted
                else { throw invalid }
            } else {
                guard row["method"] == nil else { throw invalid }
                if row["httpGeneration"] != nil || row["workspace"] != nil || row["owner"] != nil {
                    guard let generation = row["httpGeneration"]?.uuid, generations.insert(generation).inserted,
                          row["workspace"]?.uuid == workspaceID, row["owner"]?.uuid != nil else { throw invalid }
                }
            }
        }
    }

    mutating func migrateAccounts() throws {
        reconcileAccounts()
        try validateAccounts()
        schemaVersion = Self.currentSchema
    }
}
