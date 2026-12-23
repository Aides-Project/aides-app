import AidesCore
import Foundation

/// A valid token reply arrived after its authority ended. Tell a concurrent
/// disconnect the result of revoking the new token, not the consumed one.
struct OAuthInterruptedRotation: Error {
    let outcome: String?
}

extension OAuthCoordinator {
    func credential(_ account: HostAccount, host: Host, store: StateStore<ServerState>,
                    check: @escaping @Sendable () async throws -> Void) async throws -> HostAccountSecret {
        try await check()
        let state = await store.snapshot()
        try account.validateOwner(in:state)
        guard state.components.connections[account.id] == (try CJ.encoding(account)),
              let provider = profile(for:account,in:state) else { throw ComponentAdapterError.unavailable }
        let lease = try state.connectionLease(account.id)
        let key = Key(store:ObjectIdentifier(store),generation:account.generation)
        let vault = HostAccountVault(host:host)
        let result: Rotation
        if let flight = refreshing[key] {
            result = await flight.value
        } else {
            let current = try vault.read(account)
            guard provider.accepts(current,for:account), let expiry = current.expiresAt,
                  current.refreshPending != true, !current.expired || current.refresh != nil else {
                await invalidate(account,lease:lease,version:current.version,vault:vault,store:store,retired:false)
                throw ComponentAdapterError.unavailable
            }
            if expiry > Int(Date.now.timeIntervalSince1970) + 60 || current.refresh == nil {
                try await check()
                let latest = await store.snapshot()
                try provider.requireCurrent(for:account,in:latest)
                guard try latest.connectionLease(account.id) == lease,
                      latest.components.connections[account.id] == (try CJ.encoding(account)),
                      try vault.read(account).version == current.version, !current.expired
                else { throw ComponentAdapterError.unavailable }
                return current
            }
            let flight = Task {
                await self.rotate(account,lease:lease,current:current,provider:provider,vault:vault,store:store,check:check)
            }
            refreshing[key] = flight
            result = await flight.value
            refreshing[key] = nil
        }
        try await check()
        let latest = await store.snapshot()
        try provider.requireCurrent(for:account,in:latest)
        guard try latest.connectionLease(account.id) == lease,
              case .success(let fresh) = result, !fresh.expired, provider.accepts(fresh,for:account),
              latest.components.connections[account.id] == (try CJ.encoding(account)),
              try vault.read(account).version == fresh.version else { throw ComponentAdapterError.unavailable }
        return fresh
    }

    private func invalidate(_ account: HostAccount, lease: UUID, version: UUID, vault: HostAccountVault,
                            store: StateStore<ServerState>, retired: Bool) async {
        do {
            let operations = try await store.update { state in
                guard try state.connectionLease(account.id) == lease,
                      state.components.connections[account.id] == (try CJ.encoding(account)),
                      try vault.read(account).version == version else { throw ComponentAdapterError.conflict }
                try state.editContext(state.contextRevision ?? 0,device:account.owner)
                return try state.requireReauthorization(account.id,retired:retired)
            }
            await ServiceApprovals.shared.invalidate(store,operations:operations)
            if retired { try vault.remove(account.generation) }
        } catch { /* A lost lease cannot change the replacement or disconnected grant. */ }
    }

    private func rotate(_ account: HostAccount, lease: UUID, current: HostAccountSecret, provider: OAuthProvider,
                        vault: HostAccountVault, store: StateStore<ServerState>,
                        check: @escaping @Sendable () async throws -> Void) async -> Rotation {
        guard let refresh = current.refresh, let registration = current.oauth else { return .failed }
        let validate: @Sendable (ServerState) throws -> Void = { state in
            try provider.requireCurrent(for:account,in:state)
            guard try state.connectionLease(account.id) == lease else { throw ComponentAdapterError.conflict }
        }
        // Persist a one-use claim *before* sending. After a crash or uncertain
        // delivery, no caller can replay a potentially consumed refresh token.
        let claimed = current.claimingRefresh()
        // Resolve DNS and verify TLS before spending the token. An offline
        // machine can retry the next safe read if nothing was sent.
        let claim: @Sendable () async throws -> Void = {
            try await check()
            try await vault.replace(claimed,for:account,expected:current.version,store:store,validate:validate)
        }
        let fresh: HostAccountSecret
        do {
            // The host owns this shared rotation after the claim. An individual
            // caller losing its lease must not retire other devices' grants.
            fresh = try await provider.exchange(.refresh(refresh),account:account,
                                                registration:registration,transport:transport,beforeRefreshWrite:claim) {
                try await store.inspect { state,_ in
                    guard (try? validate(state)) != nil,
                          state.components.connections[account.id] == (try? CJ.encoding(account)),
                          let version = try? vault.read(account).version, version == current.version || version == claimed.version
                    else { throw OAuthInterruptedRotation(outcome:nil) }
                }
            }
        } catch let interrupted as OAuthInterruptedRotation {
            if let outcome = interrupted.outcome { return .withdrawn(outcome) }
            return .failed
        } catch ComponentAdapterError.denied {
            await invalidate(account,lease:lease,version:claimed.version,vault:vault,store:store,retired:true)
            return .failed
        } catch {
            // Only quarantine if a write was actually attempted. Keep the
            // previous grant for a best-effort revoke, never for a replay.
            await invalidate(account,lease:lease,version:claimed.version,vault:vault,store:store,retired:false)
            return .failed
        }
        do {
            try await vault.replace(fresh,for:account,expected:claimed.version,store:store,validate:validate)
            return .success(fresh)
        } catch {
            // A late successful rotation must never resurrect a removed grant.
            return .withdrawn(await provider.withdraw(fresh,for:account,transport:transport))
        }
    }

    func disconnect(_ account: HostAccount, device: UUID, service: AidesService, revision: Int) async throws -> CJ {
        let vault = HostAccountVault(host:service.host)
        let key = Key(store:ObjectIdentifier(service.store),generation:account.generation)
        let flight = refreshing[key]
        let prior = try await service.store.update { state -> HostAccountSecret? in
            guard state.components.connections[account.id] == (try CJ.encoding(account)),
                  account.workspace == state.workspaceID, account.method == "oauth"
            else { throw ComponentAdapterError.conflict }
            try state.editContext(revision,device:device)
            let old = try? vault.read(account)
            state.retireAccount(account.id)
            return old
        }
        try vault.remove(account.generation)
        let status: String
        if case .withdrawn(let outcome) = await (flight ?? refreshing[key])?.value {
            status = outcome
        } else if let prior, let provider = profile(for:account,in:await service.store.snapshot()),
                  provider.accepts(prior,for:account) {
            let cleanup = await provider.withdraw(prior,for:account,transport:transport)
            // A lost rotation response may have left a different credential
            // outstanding. Acceptance of the previous token is not a receipt for it.
            status = prior.refreshPending == true ? "unconfirmed" : cleanup
        } else { status = "unconfirmed" }
        try await service.store.snapshot().requirePairedDevice(device)
        return .object(["local":.string("disconnected"),"provider":.string(status)])
    }
}
