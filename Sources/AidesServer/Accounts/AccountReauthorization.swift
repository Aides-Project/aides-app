import AidesCore
import Foundation

extension ServerState {
    mutating func captureAccountRecovery(_ id: UUID) throws {
        if accounts.links[id] == nil { reconcileAccounts() }
        guard accounts.links[id] != nil else { throw ComponentAdapterError.denied }
        if components.connections[id] == nil, accounts.links[id]?.recovery?["row"]?["id"]?.uuid == id { return }
        let recovery = try AccountRecovery(id,state:self)
        accounts.links[id]?.recovery = try .encoding(recovery)
    }

    func recoveryBindings(_ id: UUID) -> Set<UUID> {
        Set(accounts.links[id]?.recovery?["choices"]?.list.compactMap { $0["id"]?.uuid } ?? [])
    }

    /// When the provider refuses the grant, drop the live row and revoke
    /// leases just as on disconnect. An uncertain refresh instead leaves the
    /// claimed credential available solely for a subsequent revocation.
    mutating func requireReauthorization(_ id: UUID, retired: Bool) throws -> Set<UUID> {
        if accounts.links[id] == nil { reconcileAccounts() }
        guard var link = accounts.links[id], link.status == .active, components.connections[id] != nil
        else { throw ComponentAdapterError.conflict }
        let operations = try stopConnectionWork([id])
        link.status = .reauthorizationRequired
        link.generation = UUID()
        accounts.links[id] = link
        if retired {
            try captureAccountRecovery(id)
            retireAccount(id)
        } else if let row = components.connections[id], DriveUse.matches(.null,account:row) ||
                    AccountRecovery.restrictedProfiles.contains(row["declaration"]?.text ?? "") {
            // Uncertain rotation: keep the secret solely for withdrawal.
            // No provider-derived selections may remain usable or recoverable.
            purgeConnectionContent([id])
        }
        return operations
    }
}

/// Pins the selected workspace identity and connection *before* opening the
/// browser. The provider must independently prove that identity at commit.
/// No inference from an email address, label or an arbitrary OAuth subject.
struct AccountReauthorization: Sendable {
    let prior: HostAccount
    let live: Bool
    private let identity: UUID
    private let identityGeneration: UUID
    private let linkGeneration: UUID
    private let proof: CJ
    private let installationGeneration: UUID
    private let impact: CJ
    private let bindings: [AccountRecovery.Choice]?

    static func begin(_ p: CJ, account: HostAccount, state: ServerState) throws -> Self? {
        guard p["reauthorizeConnection"] != nil else { return nil }
        let id = try p.identifier("reauthorizeConnection")
        guard p["identity"] == nil, let link = state.accounts.links[id],
              let identity = state.accounts.identities[link.account], let proof = identity.proof, proof != .null,
              let row = state.components.connections[id] ?? link.recovery?["row"],
              let generation = state.installed?[account.installation.uuidString]?.generation
        else { throw ComponentAdapterError.denied }
        let prior = try HostAccount.decode(row)
        guard prior.id == id, prior.method == "oauth", prior.workspace == account.workspace,
              prior.owner == account.owner, prior.installation == account.installation,
              prior.entry == account.entry, prior.declaration == account.declaration,
              prior.origin == account.origin, prior.endpoint == account.endpoint,
              prior.privateNetwork == account.privateNetwork, account.method == prior.method
        else { throw ComponentAdapterError.denied }
        let result = Self(prior:prior,live:state.components.connections[id] != nil,
                          identity:identity.id,identityGeneration:identity.generation,linkGeneration:link.generation,
                          proof:proof,installationGeneration:generation,
                          impact:try state.accountCleanupImpact([id],removing:false),
                          bindings:state.components.connections[id] == nil ? nil : try AccountRecovery(id,state:state).choices)
        try result.check(state)
        return result
    }

    func check(_ state: ServerState) throws {
        try prior.validateOwner(in:state)
        let row = state.components.connections[prior.id]
        guard let link = state.accounts.links[prior.id], link.account == identity,
              link.generation == linkGeneration, !link.paused, link.cleanup == nil,
              let record = state.accounts.identities[identity], record.generation == identityGeneration,
              !record.paused, record.proof == proof,
              state.installed?[prior.installation.uuidString]?.generation == installationGeneration,
              live == (row != nil), (row ?? link.recovery?["row"]) == (try CJ.encoding(prior)),
              live || (link.recovery?["installationGeneration"]?.uuid == installationGeneration &&
                       [.disconnected,.reauthorizationRequired].contains(link.status))
        else { throw ComponentAdapterError.conflict }
    }

    func commit(_ account: HostAccount, verified: CJ?, in state: inout ServerState) throws {
        try check(state)
        guard try state.accountCleanupImpact([prior.id],removing:false) == impact,
              try !live || AccountRecovery(prior.id,state:state).choices == bindings
        else { throw ComponentAdapterError.conflict }
        guard verified == proof, account.id == prior.id, account.generation != prior.generation,
              AccountRecovery.sameSubject(prior,account,proof:proof), account.method == "oauth",
              account.workspace == prior.workspace, account.owner == prior.owner,
              account.installation == prior.installation, account.entry == prior.entry,
              account.declaration == prior.declaration, account.origin == prior.origin,
              account.endpoint == prior.endpoint, account.privateNetwork == prior.privateNetwork
        else { throw ComponentAdapterError.denied }
        if live {
            try state.stopConnectionWork([account.id])
            try state.captureAccountRecovery(account.id)
            state.retireAccount(account.id)
        }
        guard var link = state.accounts.links[account.id], let value = link.recovery else {
            throw ComponentAdapterError.conflict
        }
        var recovery = try AccountRecovery(from:value)
        recovery.replacement = account.generation
        link.status = .active
        link.generation = UUID()
        link.suspension = nil
        link.recovery = try .encoding(recovery)
        state.accounts.links[account.id] = link
    }
}
