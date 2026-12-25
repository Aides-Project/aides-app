import AidesCore
import Foundation

extension OAuthIdentityChoice {
    struct Mismatch: Error {}

    private static func leases(_ domain: OAuthIdentityNamespace?, in state: ServerState) -> [UUID:Lease] {
        guard let domain else { return [:] }
        var result = [UUID:Lease]()
        for (key,identity) in state.accounts.identities {
            guard identity.id == key, let proof = identity.proof, domain.contains(proof) else { continue }
            result[key] = Lease(proof:proof,generation:identity.generation,paused:identity.paused)
        }
        return result
    }

    static func options(_ provider: OAuthProvider, in state: ServerState) -> [CJ] {
        leases(provider.identityNamespace,in:state).sorted { $0.key.uuidString < $1.key.uuidString }.compactMap { id,lease in
            guard !lease.paused, let identity = state.accounts.identities[id] else { return nil }
            return CJ.object(["id":.id(id),"name":.string(identity.name)])
        }
    }

    static func begin(_ fields: CJ, account: HostAccount, provider: OAuthProvider,
                      state: ServerState) throws -> Self {
        let id = try fields["identity"].map { _ in try fields.identifier("identity") }
        let result = Self(selected:id,known:leases(provider.identityNamespace,in:state))
        if id != nil {
            guard fields["reauthorizeConnection"] == nil, account.subject == "oauth",
                  account.entry == provider.connectorEntry, provider.verifiesIdentity else { throw ComponentAdapterError.denied }
            try result.check(state)
        }
        return result
    }

    func check(_ state: ServerState) throws {
        guard let id = selected else { return }
        guard let expected = known[id], !expected.paused,
              let value = state.accounts.identities[id], value.id == id, !value.paused,
              value.generation == expected.generation, value.proof == expected.proof
        else { throw ComponentAdapterError.denied }
    }

    /// Runs in the vault publication transaction. A new grant cannot take
    /// over a suspended identity even if the client predates identity hints.
    func commit(_ account: HostAccount, secret: HostAccountSecret, provider: OAuthProvider,
                in state: inout ServerState) throws {
        try check(state)
        guard let domain = provider.identityNamespace,
              let actual = try Self.proof(account,secret:secret,provider:provider) else {
            if selected != nil { throw Mismatch() }
            return
        }
        let current = Self.leases(domain,in:state).filter { $0.value.proof == actual }
        guard !current.values.contains(where:\.paused),
              known.filter({ $0.value.proof == actual }).allSatisfy({ current[$0.key] == $0.value })
        else { throw ComponentAdapterError.denied }
        if let id = selected {
            guard known[id]?.proof == actual else { throw Mismatch() }
            try state.linkAccount(account.id,to:id)
        } else {
            // No implicit merge, including for older clients. A second
            // sign-in must never silently repoint existing bindings.
            state.reconcileAccounts()
            guard let key = state.accounts.links[account.id]?.account,
                  state.accounts.identities[key]?.proof == nil else { throw ComponentAdapterError.denied }
            state.accounts.identities[key]?.proof = actual
            state.accounts.identities[key]?.provider = domain.provider
        }
    }
}

extension OAuthCoordinator {
    /// Reconstruct only proofs backed by a compatible host vault envelope.
    /// No network access, token rotation, account merging or grant changes.
    func backfillIdentities(store: StateStore<ServerState>, host: Host) async throws {
        let state = await store.snapshot()
        let vault = HostAccountVault(host:host)
        var changes = [UUID:(WorkspaceConnection, CJ, CJ, String)]()
        for (id,link) in state.accounts.links where state.accountState(id) == .active {
            guard state.accounts.identities[link.account]?.proof == nil,
                  let row = state.components.connections[id], row["method"] == .string("oauth"),
                  let account = try? HostAccount.decode(row), account.id == id,
                  let provider = profile(for:account,in:state), let namespace = provider.identityNamespace,
                  (try? provider.requireCurrent(for:account,in:state)) != nil,
                  (try? account.validateAuthorization(in:state)) != nil,
                  let secret = try? vault.read(account),
                  let proof = try? OAuthIdentityChoice.proof(account,secret:secret,provider:provider) else { continue }
            changes[id] = (link,row,proof,namespace.provider)
        }
        guard !changes.isEmpty else { return }
        try await store.update { [changes] current in
            for (id,(link,row,proof,name)) in changes {
                guard current.accounts.links[id] == link, current.components.connections[id] == row,
                      current.accountState(id) == .active, current.accounts.identities[link.account]?.proof == nil,
                      !current.accounts.links.contains(where:{ $0.key != id && $0.value.account == link.account })
                else { continue }
                current.accounts.identities[link.account]?.proof = proof
                current.accounts.identities[link.account]?.provider = name
            }
        }
    }
}
