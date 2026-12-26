import AidesCore
import Foundation

extension OperationGateway {
    func accountRetirement(_ p: CJ, device: UUID, service: AidesService) async throws -> CJ {
        let state = await service.store.snapshot()
        let principal = try policy.page(device, in:state)
        guard registry.workspace == service.host.directory, p["workspaceID"]?.uuid == principal.workspace
        else { throw ComponentAdapterError.denied }
        let store = ObjectIdentifier(service.store)
        switch try p.field("action") {
        case "accountReceipts":
            try p.fields("action workspaceID revision hostCapabilities", "accountReceipts")
            return .object(["receipts":.array(try state.retirementReceipts().map(\.projection))])
        case "accountCleanup":
            try p.fields("action workspaceID revision hostCapabilities receipt", "accountCleanup")
            let id = try p.identifier("receipt")
            guard let revision = p["revision"]?.intValue else { throw ComponentAdapterError.invalid }
            return try await service.store.update { current in
                guard try policy.page(device, in:current) == principal,
                      let row = current.accountRetirements?[id] else { throw ComponentAdapterError.denied }
                let receipt = try RetirementReceipt.decode(row, id:id)
                if receipt.pending.isEmpty { return receipt.projection }
                try current.editContext(revision, device:device)
                return try current.cleanRetirement(id, vault:HostAccountVault(host:service.host)).projection
            }
        case "accountImpact":
            let scope = try RetirementScope(p, device:device)
            let plan = try AccountRetirement(scope, in:state)
            let id = await RetirementReviews.shared.present(scope, stamp:plan.stamp, store:store)
            var fields = plan.impact
            fields["preview"] = .id(id)
            return .object(fields)
        case "accountRemove", "accountDisconnect":
            let id = try p.identifier("preview")
            let scope = try RetirementScope(p, device:device)
            let receipt = try await RetirementReviews.shared.confirm(id, scope:scope, store:store) { stamp in
                try await OAuthCoordinator.current.retire(scope, id:id, stamp:stamp, service:service)
            }
            guard try policy.page(device, in:await service.store.snapshot()) == principal
            else { throw ComponentAdapterError.denied }
            return receipt.projection
        default: throw ComponentAdapterError.invalid
        }
    }
}

extension OAuthCoordinator {
    /// The old endpoint can only disconnect one still-live row at the exact
    /// reviewed revision. It cannot request removal or restore a saved link.
    func legacyRetirement(_ row: CJ, device: UUID, service: AidesService, revision: Int) async throws -> CJ {
        let state = await service.store.snapshot()
        let connection = try row.identifier("id")
        guard let account = state.accounts.links[connection]?.account,
              state.components.connections[connection] == row, let workspace = state.workspaceID
        else { throw ComponentAdapterError.conflict }
        let fields: CJ = .object(["action":.string("accountImpact"), "remove":.bool(false),
            "revision":.int(revision), "workspaceID":.id(workspace), "account":.id(account),
            "connections":.array([.id(connection)])])
        let scope = try RetirementScope(fields, device:device)
        let plan = try AccountRetirement(scope, in:state)
        // Nextcloud withdrawal requires an explicit list of affected grants.
        guard plan.impact["nextcloud"] == nil else { throw ComponentAdapterError.denied }
        let receipt = try await retire(scope, id:UUID(), stamp:plan.stamp, service:service)
        let status = receipt.results.first?.provider ?? "unconfirmed"
        var reply: [String:CJ] = ["local":.string("disconnected"),
                                "provider":.string(status == "manual" ? "notRequested" : status)]
        if !receipt.pending.isEmpty { reply["cleanupPending"] = .bool(true) }
        return .object(reply)
    }

    func retire(_ scope: RetirementScope, id: UUID, stamp: String?, service: AidesService) async throws -> RetirementReceipt {
        let vault = HostAccountVault(host:service.host)
        let store = service.store
        // Pin concurrent single-use refreshes before suspending on the store.
        let flights = refreshing.filter { $0.key.store == ObjectIdentifier(store) }
        let commit = try await store.update { state -> ([RetiredOAuthGrant], Set<UUID>)? in
            guard try Policy().page(scope.device, in:state).workspace == scope.workspace
            else { throw ComponentAdapterError.denied }
            if let existing = state.accountRetirements?[id] {
                let receipt = try RetirementReceipt.decode(existing, id:id)
                guard receipt.scopeDigest == (try TaskBasis.fingerprint(scope))
                else { throw ComponentAdapterError.conflict }
                return nil
            }
            guard let stamp else { throw ComponentAdapterError.conflict }
            let plan = try AccountRetirement(scope, in:state)
            guard stamp == plan.stamp else { throw ComponentAdapterError.conflict }
            return try state.commitRetirement(plan, scope:scope, id:id, vault:vault)
        }
        if let (grants, revoked) = commit {
            await ServiceApprovals.shared.invalidate(store, operations:revoked)
            await AccountConnectionWork.shared.cancelStale(in:store)
            await NextcloudLoginWire.shared.cancelStale(in:store)
            invalidateSuspended(in:await store.snapshot(), store:store)
            // By now no old token is routable. Failed file deletion remains
            // journaled and cannot suppress the independent withdrawal attempt.
            _ = try? await store.update { state in try state.cleanRetirement(id, vault:vault) }
            if !grants.isEmpty {
                let statuses = await withTaskGroup(of:(UUID,String).self, returning:[UUID:String].self) { group in
                    let xero = grants.filter { $0.account.entry == "xero" }
                    if let representative = xero.first, scope.xeroRevokeAll == true {
                        // A single upstream action covers this entire user.
                        // Never spend a token whose refresh result is uncertain.
                        let rotating = xero.contains { grant in
                            let key = Key(store:ObjectIdentifier(store), generation:grant.account.generation)
                            return flights[key] != nil || refreshing[key] != nil || grant.prior?.refreshPending == true
                        }
                        if !rotating {
                            group.addTask {
                                let status = await self.withdrawXero(representative,scope:scope,receipt:id,store:store)
                                return (representative.account.id,status)
                            }
                        }
                    }
                    for grant in grants where grant.account.entry != "xero" {
                        let key = Key(store:ObjectIdentifier(store), generation:grant.account.generation)
                        let flight = flights[key] ?? refreshing[key]
                        group.addTask {
                            if grant.account.isNextcloud {
                                let status = await grant.withdrawNextcloud(scope:scope, receipt:id, service:service,
                                                                            transport:self.transport)
                                return (grant.account.id,status)
                            }
                            let status = await self.withdrawRetired(grant, flight:flight, store:store)
                            return (grant.account.id,status)
                        }
                    }
                    var outcomes = [UUID:String]()
                    for await (key,value) in group { outcomes[key] = value }
                    if let first = xero.first, let status = outcomes[first.account.id] {
                        for grant in xero { outcomes[grant.account.id] = status }
                    }
                    return outcomes
                }
                try await store.update { state in
                    guard let row = state.accountRetirements?[id] else { throw ComponentAdapterError.conflict }
                    var receipt = try RetirementReceipt.decode(row, id:id)
                    for index in receipt.results.indices {
                        if let status = statuses[receipt.results[index].connection] { receipt.results[index].provider = status }
                    }
                    try state.saveRetirement(receipt)
                }
            }
        }
        let latest = await store.snapshot()
        guard try Policy().page(scope.device, in:latest).workspace == scope.workspace,
              let row = latest.accountRetirements?[id] else { throw ComponentAdapterError.denied }
        return try RetirementReceipt.decode(row, id:id)
    }

    private func withdrawXero(_ grant: RetiredOAuthGrant, scope: RetirementScope, receipt: UUID,
                              store: StateStore<ServerState>) async -> String {
        let account = grant.account
        guard scope.xeroRevokeAll == true, account.entry == "xero", let prior = grant.prior,
              let provider = profile(for:account,in:await store.snapshot()),
              provider.ecosystem?.family == .xero, provider.accepts(prior,for:account),
              let digest = try? TaskBasis.fingerprint(scope) else { return "unconfirmed" }
        return await GroupXeroOAuth.withdraw(prior,for:account,provider:provider,transport:transport) {
            let state = await store.snapshot()
            try provider.requireCurrent(for:account,in:state)
            guard try Policy().page(scope.device,in:state).workspace == scope.workspace,
                  state.components.connections[account.id] == nil,
                  !state.components.connections.values.contains(where:{
                      $0["entry"] == .string("xero") && $0["subject"] == .string(account.subject)
                  }),
                  let row = state.accountRetirements?[receipt],
                  let record = try? RetirementReceipt.decode(row,id:receipt), record.scopeDigest == digest,
                  record.results.contains(where:{
                      $0.connection == account.id && $0.xero == true && $0.provider == "unconfirmed"
                  }) else { throw ComponentAdapterError.denied }
        }
    }

    private func withdrawRetired(_ grant: RetiredOAuthGrant, flight: Task<Rotation,Never>?,
                                 store: StateStore<ServerState>) async -> String {
        if case .withdrawn(let outcome) = await flight?.value { return outcome }
        let account = grant.account
        guard let prior = grant.prior else { return "unconfirmed" }
        let outcome: String
        if GoogleDrivePurpose(rawValue:account.entry) != nil {
            outcome = await GoogleDriveOAuth.withdrawRetired(prior,for:account,transport:transport)
        } else if account.entry == "vercel" {
            outcome = await VercelOAuth.withdrawRetired(prior,for:account,transport:transport)
        } else if account.entry == "cloudflare" {
            outcome = await CloudflareOAuth.withdrawRetired(prior,for:account,transport:transport)
        } else if account.entry == "gmail" {
            outcome = await GmailOAuth.withdrawRetired(prior,for:account,transport:transport)
        } else if account.entry == "gmailagent" {
            outcome = await GmailAgentOAuth.withdrawRetired(prior,for:account,transport:transport)
        } else {
            guard let provider = profile(for:account, in:await store.snapshot()),
                  provider.accepts(prior, for:account) else { return "unconfirmed" }
            outcome = await provider.withdraw(prior, for:account, transport:transport)
        }
        // A missing refresh reply may have issued another token. A response
        // about its predecessor cannot confirm withdrawal of that token.
        return prior.refreshPending == true ? "unconfirmed" : outcome
    }
}
