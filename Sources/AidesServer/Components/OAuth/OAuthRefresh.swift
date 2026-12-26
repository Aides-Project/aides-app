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
        try Task.checkCancellation()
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
            try provider.requireCurrent(for:account,in:state)
            result = await flight.value
        } else {
            let current = try vault.read(account)
            // An incompatible registration (e.g. a pre-issuer Google pin)
            // is unavailable even if its old installation is no longer trusted.
            // A rejected installation cannot change the saved grant either.
            let compatible = provider.accepts(current,for:account)
            do { try provider.requireCurrent(for:account,in:state) }
            catch ComponentAdapterError.denied where !compatible { throw ComponentAdapterError.unavailable }
            guard compatible, current.expiresAt != nil || provider.isMastodon,
                  current.refreshPending != true, !current.expired || current.refresh != nil else {
                await invalidate(account,lease:lease,version:current.version,vault:vault,store:store,retired:false)
                throw ComponentAdapterError.unavailable
            }
            if current.refreshExpired {
                await invalidate(account,lease:lease,version:current.version,vault:vault,store:store,retired:true)
                throw ComponentAdapterError.unavailable
            }
            if current.refresh == nil || (current.expiresAt ?? 0) > Int(Date.now.timeIntervalSince1970) + 60 {
                try await check()
                let latest = await store.snapshot()
                try provider.requireCurrent(for:account,in:latest)
                guard try latest.connectionLease(account.id) == lease,
                      latest.components.connections[account.id] == (try CJ.encoding(account)),
                      try vault.read(account).version == current.version, !current.expired
                else { throw ComponentAdapterError.unavailable }
                try Task.checkCancellation()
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
        // Cancelling one waiter must neither release a credential to that
        // caller nor cancel a rotation already claimed for the connection.
        try Task.checkCancellation()
        return fresh
    }

    private func invalidate(_ account: HostAccount, lease: UUID, version: UUID, vault: HostAccountVault,
                            store: StateStore<ServerState>, retired: Bool) async {
        do {
            let (operations, cleanup) = try await store.update { state in
                guard try state.connectionLease(account.id) == lease,
                      state.components.connections[account.id] == (try CJ.encoding(account)),
                      try vault.read(account).version == version else { throw ComponentAdapterError.conflict }
                // The server owns this refresh claim. A pairing UUID is
                // neither needed nor valid authority for provider invalidation.
                try account.validateOwner(in:state)
                state.contextRevision = (state.contextRevision ?? 0) + 1
                state.revise()
                let operations = try state.requireReauthorization(account.id,retired:retired)
                return (operations,retired ? try state.journalRevokedGrant(account) : nil)
            }
            await ServiceApprovals.shared.invalidate(store,operations:operations)
            if retired { try await vault.removeRevoked(account,cleanup:cleanup,store:store) }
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
            if provider.github != nil, fresh.access == current.access {
                await invalidate(account,lease:lease,version:claimed.version,vault:vault,store:store,retired:true)
                return .failed
            }
            try await vault.replace(fresh,for:account,expected:claimed.version,store:store,validate:validate)
            return .success(fresh)
        } catch {
            // A late successful rotation must never resurrect a removed grant.
            return .withdrawn(await provider.withdraw(fresh,for:account,transport:transport))
        }
    }

    func disconnect(_ account: HostAccount, device: UUID, service: AidesService, revision: Int) async throws -> CJ {
        guard account.method == "oauth" else { throw ComponentAdapterError.denied }
        return try await legacyRetirement(CJ.encoding(account), device:device, service:service, revision:revision)
    }
}
