import AidesCore
import Foundation

/// A plan computed entirely from the locked workspace state. The client gets
/// counts and display labels only, never a service principal, endpoint or key.
struct AccountRetirement {
    let ids: [UUID]
    let bindings: Set<UUID>
    let impact: [String:CJ]
    let stamp: String

    init(_ scope: RetirementScope, in state: ServerState) throws {
        guard scope.workspace == state.workspaceID, scope.revision == state.contextRevision,
              let identity = state.accounts.identities[scope.identity], identity.id == scope.identity
        else { throw ComponentAdapterError.conflict }
        let selected = scope.selection ?? state.accounts.links.compactMap {
            $0.value.account == scope.identity ? $0.key : nil
        }.sorted()
        guard !selected.isEmpty else { throw ComponentAdapterError.conflict }
        let targets = Set(selected)
        let cleanup = try state.accountCleanupImpact(targets, removing:scope.removing)
        var evidence = [try CJ.encoding(identity), cleanup]
        var components: [UUID:String] = [:]
        var oauth = 0, manual = 0
        var nextcloud = [CJ]()
        var xero = [CJ](), xeroSubjects = Set<String>()
        for id in selected {
            guard let link = state.accounts.links[id], link.account == scope.identity,
                  let row = state.components.connections[id] ?? link.recovery?["row"],
                  row["id"]?.uuid == id, let installation = row["installation"]?.uuid,
                  row["workspace"] == nil || row["workspace"]?.uuid == scope.workspace
            else { throw ComponentAdapterError.conflict }
            let package = state.installed?[installation.uuidString]
            components[installation] = package?.manifest.name ?? row["entry"]?.text
            evidence.append(.array([.id(id), try .encoding(link), row, package?.generation.map(CJ.id) ?? .null]))
            if state.components.connections[id] != nil {
                if row["method"] == .string("oauth") {
                    oauth += 1
                    if row["entry"] == .string("xero") {
                        let account = try HostAccount.decode(row)
                        xeroSubjects.insert(account.subject)
                        xero.append(.object(["connection":.id(id),"entry":.string("xero"),"name":.string(account.name)]))
                    }
                }
                else if let account = try? HostAccount.decode(row), account.isNextcloud {
                    nextcloud.append(.object(["connection":.id(id), "entry":.string(account.entry),
                                              "name":.string(account.name)]))
                } else { manual += 1 }
            }
        }
        // Do not follow stale recovery IDs. A binding may since have been
        // explicitly assigned to another principal.
        let affected = (state.bindings ?? []).filter {
            $0.kind == .connector && state.components.settings[$0.id]?["connection"]?.uuid.map(targets.contains) == true
        }
        let bindingIDs = Set(affected.map(\.id))
        let areas = Set(affected.map(\.area))
        for binding in affected {
            evidence.append(.array([try .encoding(binding), state.components.settings[binding.id] ?? .null]))
        }
        let plans = state.components.rules.filter { $0.value["binding"]?.uuid.map(bindingIDs.contains) == true }
        for key in plans.keys.sorted() {
            evidence.append(.array([.id(key), plans[key] ?? .null]))
        }
        var fields = cleanup.objectValue ?? [:]
        fields["revision"] = nil
        fields["connections"] = .int(selected.count)
        fields["components"] = .array(components.values.sorted().map(CJ.string))
        fields["areas"] = .array(areas.map { id in
            state.app.areas.first { $0.id == id }?.name ?? String(id.uuidString.prefix(8))
        }.sorted().map(CJ.string))
        fields["bindings"] = .int(bindingIDs.count)
        fields["plans"] = .int(plans.count)
        fields["oauth"] = .int(oauth)
        fields["manual"] = .int(manual)
        if !nextcloud.isEmpty { fields["nextcloud"] = .array(nextcloud) }
        if !xero.isEmpty {
            // Disconnecting only one of several grants must never invalidate
            // an unselected sibling, even in a different identity group.
            fields["xero"] = .array(xero)
            let hasSibling = state.components.connections.contains { id,row in
                !targets.contains(id) && row["entry"] == .string("xero") &&
                    xeroSubjects.contains(row["subject"]?.text ?? "")
            }
            let singleUser = xeroSubjects.count == 1 &&
                xeroSubjects.first?.wholeMatch(of:/[0-9a-f]{32}/) != nil
            fields["xeroCanRevokeAll"] = .bool(singleUser && !hasSibling)
        }
        if scope.xeroRevokeAll == true, fields["xeroCanRevokeAll"] != .bool(true) {
            throw ComponentAdapterError.denied
        }
        evidence.append(.object(fields))
        ids = selected
        bindings = bindingIDs
        impact = fields
        stamp = try TaskBasis.fingerprint(evidence)
    }
}

/// A reviewed provider grant can be used once for cleanup by the host.
/// It never enters the confirmation ticket, database, response or retry log.
struct RetiredOAuthGrant: Sendable {
    let account: HostAccount
    let prior: HostAccountSecret?
}

extension ServerState {
    func retirementReceipts() throws -> [RetirementReceipt] {
        try (accountRetirements ?? [:]).map {
            try RetirementReceipt.decode($0.value, id:$0.key)
        }.sorted { $0.revision > $1.revision }
    }

    mutating func saveRetirement(_ receipt: RetirementReceipt) throws {
        if accountRetirements == nil { accountRetirements = [:] }
        accountRetirements?[receipt.id] = try .encoding(receipt)
        // Bound completed history. Unresolved cleanup must survive both
        // removal of the identity and further unrelated account activity.
        if (accountRetirements?.count ?? 0) > 64 {
            for old in try retirementReceipts().filter({ $0.pending.isEmpty }).dropFirst(64) {
                accountRetirements?[old.id] = nil
            }
        }
    }

    mutating func commitRetirement(_ plan: AccountRetirement, scope: RetirementScope, id: UUID,
                                   vault: HostAccountVault) throws -> ([RetiredOAuthGrant], Set<UUID>) {
        try editContext(scope.revision, device:scope.device)
        var grants: [RetiredOAuthGrant] = []
        var receipt = RetirementReceipt(id:id, scopeDigest:try TaskBasis.fingerprint(scope),
            revision:scope.revision, removing:scope.removing, pending:[], results:[])
        let ids = Set(plan.ids)
        // Fence stale pages, running writes and pending agent decisions before
        // recording the page versions eligible for later, explicit recovery.
        let now = Date.now
        let revoked = try stopConnectionWork(ids, now:now)
        // Recovery keeps the logical connection ID. A resource selection
        // minted before disconnect still belongs to its old authorization.
        context.connectionHandoffFloors = context.connectionHandoffFloors.filter { now.timeIntervalSince($0.value) < 120 }
        for key in ids { context.connectionHandoffFloors[key] = now }
        if !scope.removing {
            for key in plan.ids where components.connections[key] != nil {
                try captureAccountRecovery(key)
            }
        }
        try purgeAccountContent(ids, removing:scope.removing)
        for key in plan.ids {
            var status = "notRequested"
            var nextcloud: Bool?, xero: Bool?
            if let row = components.connections[key] {
                let generation = row["generation"]?.uuid ?? row["httpGeneration"]?.uuid
                if generation == nil {
                    guard row["generation"] == nil, row["httpGeneration"] == nil,
                          row["method"] == nil, row["owner"] == nil else { throw ComponentAdapterError.invalid }
                }
                receipt.pending.append(.init(generation:generation ?? key, legacy:generation == nil))
                if row["entry"] == .string("xero"), row["method"] == .string("oauth") { xero = true }
                if xero == true, scope.xeroRevokeAll != true {
                    // No remote withdrawal was requested. Do not even read
                    // the credential into the post-commit cleanup task.
                    status = "notRequested"
                } else if row["method"] == .string("oauth") || (try? HostAccount.decode(row).isNextcloud) == true {
                    let account = try HostAccount.decode(row)
                    if account.isNextcloud { nextcloud = true }
                    // Even a user-approved local disconnect must not send
                    // credentials from an unverified vault to a provider.
                    let prior = (try? account.validateOwner(in:self)) != nil ? try? vault.read(account) : nil
                    grants.append(.init(account:account, prior:prior))
                    status = "unconfirmed"
                } else { status = "manual" }
                retireAccount(key)
            }
            receipt.results.append(.init(connection:key, provider:status, nextcloud:nextcloud, xero:xero))
            if scope.removing {
                accounts.links[key] = nil
            } else if accounts.links[key]?.status != .disconnected {
                accounts.links[key]?.status = .disconnected
                accounts.links[key]?.paused = false
                accounts.links[key]?.generation = UUID()
                accounts.links[key]?.suspension = nil
            }
        }
        if scope.removing {
            detach(plan.bindings)
            bindings?.removeAll { plan.bindings.contains($0.id) }
            if !accounts.links.values.contains(where: { $0.account == scope.identity }) {
                accounts.identities[scope.identity] = nil
            }
        }
        // Also invalidate pending browser selections of this identity.
        accounts.identities[scope.identity]?.generation = UUID()
        try saveRetirement(receipt)
        return (grants, revoked)
    }

    /// Always after publication. A failed transaction can leave a pending
    /// unlink for a now-missing file. Vault removal treats absence as success.
    mutating func cleanRetirement(_ id: UUID, vault: HostAccountVault) throws -> RetirementReceipt {
        guard let row = accountRetirements?[id] else { throw ComponentAdapterError.conflict }
        var receipt = try RetirementReceipt.decode(row, id:id)
        let live = Set(components.connections.values.compactMap { $0["generation"]?.uuid ?? $0["httpGeneration"]?.uuid })
        // The legacy HTTP namespace also contained cloud model credentials.
        // A stale or damaged record must never unlink another subsystem's key.
        var protected = Set(app.models.map(\.id))
        protected.formUnion(components.connections.keys)
        if let cloudCredentialIDs { protected.formUnion(cloudCredentialIDs.values) }
        receipt.pending = receipt.pending.filter { residue in
            if (residue.legacy ? protected : live).contains(residue.generation) { return true }
            do {
                try vault.remove(residue.generation, legacy:residue.legacy)
                return false
            } catch { return true }
        }
        try saveRetirement(receipt)
        return receipt
    }
}
