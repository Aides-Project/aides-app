import AidesCore
import Foundation

extension OAuthCoordinator {
    func credential(_ account: HostAccount, host: Host, store: StateStore<ServerState>,
                    check: @escaping @Sendable () async throws -> Void) async throws -> HostAccountSecret {
        try await check()
        let key = Key(store:ObjectIdentifier(store),generation:account.generation)
        let vault = HostAccountVault(host:host)
        let result: Rotation
        if let flight = refreshing[key] {
            result = await flight.value
        } else {
            let current = try vault.read(account)
            guard let provider = profile(origin:account.origin,declaration:account.declaration),
                  provider.accepts(current,for:account), current.refreshPending != true,
                  let expiry = current.expiresAt else { throw ComponentAdapterError.unavailable }
            if expiry > Int(Date.now.timeIntervalSince1970) + 60 || current.refresh == nil {
                guard !current.expired else { throw ComponentAdapterError.unavailable }
                return current
            }
            let flight = Task {
                await self.rotate(account,current:current,provider:provider,vault:vault,store:store,check:check)
            }
            refreshing[key] = flight
            result = await flight.value
            refreshing[key] = nil
        }
        guard case .success(let fresh) = result, !fresh.expired,
              try vault.read(account).version == fresh.version else { throw ComponentAdapterError.unavailable }
        try await check()
        return fresh
    }

    private func rotate(_ account: HostAccount, current: HostAccountSecret, provider: OAuthProvider,
                        vault: HostAccountVault, store: StateStore<ServerState>,
                        check: @escaping @Sendable () async throws -> Void) async -> Rotation {
        guard let refresh = current.refresh, let registration = current.oauth else { return .failed }
        // Persist a one-use claim *before* sending. After a crash or uncertain
        // delivery, no caller can replay a potentially consumed refresh token.
        let claimed = current.claimingRefresh()
        do {
            try await check()
            try await vault.replace(claimed,for:account,expected:current.version,store:store)
        } catch { return .failed }
        let fresh: HostAccountSecret
        do {
            fresh = try await provider.exchange(.refresh(refresh),account:account,
                                                registration:registration,transport:transport)
        } catch ComponentAdapterError.denied {
            // A refused grant or a changed principal/scope invalidates all Areas.
            do {
                try await store.update { state in
                    guard state.components.connections[account.id] == (try CJ.encoding(account)),
                          try vault.read(account).version == claimed.version else { throw ComponentAdapterError.conflict }
                    try state.editContext(state.contextRevision ?? 0,device:account.owner)
                    state.retireAccount(account.id)
                }
                try vault.remove(account.generation)
            } catch { /* Already retired or failed closed with the claim still in place. */ }
            return .failed
        } catch {
            // Unknown result. Require reconnect, but do not claim revocation.
            return .failed
        }
        do {
            try await vault.replace(fresh,for:account,expected:claimed.version,store:store)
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
        } else if let prior, let provider = profile(origin:account.origin,declaration:account.declaration) {
            status = await provider.withdraw(prior,for:account,transport:transport)
        } else { status = "unconfirmed" }
        try await service.store.snapshot().requirePairedDevice(device)
        return .object(["local":.string("disconnected"),"provider":.string(status)])
    }
}
