import AidesCore
import Foundation
import Vapor

extension ServerState {
    /// A lease is for use of a connection, independently of the key file's
    /// generation. Suspending a grant never rotates or removes its credentials.
    func connectionLease(_ id: UUID) throws -> UUID {
        guard accountState(id) == .active else { throw ComponentAdapterError.denied }
        return try connectionEpoch(id)
    }

    /// A locally expired manual grant can still report its own expiry to
    /// a legacy status panel. A pause disables even that panel and its cache.
    func connectionEpoch(_ id: UUID) throws -> UUID {
        guard let row = components.connections[id], trustsCredential(row) else { throw ComponentAdapterError.denied }
        guard let link = accounts.links[id] else { return id } // Before the first reconciliation.
        guard link.status == .active, !link.paused,
              let owner = accounts.identities[link.account], owner.id == link.account, !owner.paused
        else { throw ComponentAdapterError.denied }
        return link.generation
    }

    func requireActiveConnection(_ id: UUID) throws {
        _ = try connectionLease(id)
    }

    func connectionEnabled(for binding: UUID) -> Bool {
        func enabled(_ value: CJ?) -> Bool {
            guard let value else { return true }
            guard let id = value.uuid else { return false }
            return (try? connectionEpoch(id)) != nil
        }
        // An extra connector reference in legacy settings must never mask a
        // direct grant, or let a page bypass its connector's effective state.
        let settings = components.settings[binding]
        guard enabled(settings?["connection"]) else { return false }
        guard let connector = settings?["connector"]?.uuid else { return true }
        return enabled(components.settings[connector]?["connection"])
    }

    /// Keep the connector's revision and credential generation. They also
    /// identify retained drafts, resource choices and automation configuration.
    /// Change the page revision to close pre-pause clients and record handles.
    @discardableResult
    mutating func stopConnectionWork(_ connections: Set<UUID>, now: Date = .now) throws -> Set<UUID> {
        let grants = Set(components.settings.compactMap { key, settings in
            settings["connection"]?.uuid.map(connections.contains) == true ? key : nil
        })
        var affected = grants
        for index in (bindings ?? []).indices {
            guard let page = bindings?[index], [.widget, .view].contains(page.kind),
                  let connector = components.settings[page.id]?["connector"]?.uuid,
                  grants.contains(connector) else { continue }
            affected.insert(page.id)
            bindings?[index].version += 1
        }
        var revoked = Set<UUID>()
        var waiting = Set<UUID>()
        for (key, row) in components.receipts where row["binding"]?.uuid.map(affected.contains) == true ||
            row["page"]?.uuid.map(affected.contains) == true {
            context.modelApprovals[key] = nil
            context.pageResults[key] = nil
            if row["status"] == .string("waiting"), let task = row["task"]?.uuid { waiting.insert(task) }
            if row["status"] == .string("dispatching") {
                // The remote end may have applied the effect. Never acknowledge
                // cancellation or let a late response republish private data.
                var receipt = row.objectValue ?? [:]
                receipt["status"] = .string("unknown")
                for field in ["payload","review","summary","evidence"] { receipt[field] = nil }
                components.receipts[key] = .object(receipt)
                revoked.insert(key)
            }
        }
        cancelComponentReviews(affected)
        clearConnectionTickets(connections)
        for id in waiting where runs.contains(where: {
            $0.id == id && ($0.status == .waiting || $0.status == .queued) && $0.error != "componentUnknown"
        }) {
            _ = try cancelReply(id)
        }
        try resetConnectionSchedules(grants, now: now, resuming: false)
        return revoked
    }

    private mutating func resetConnectionSchedules(_ grants: Set<UUID>, now: Date, resuming: Bool) throws {
        for (id, raw) in components.rules where raw["binding"]?.uuid.map(grants.contains) == true {
            guard var rule = try? automation(raw), rule.enabled else { continue }
            // Preserve the event deduplication ledger, budget, committed
            // snapshot and throttle. A partial read is never a published result.
            rule.version += 1
            rule.pending.removeAll()
            if rule.current != nil || rule.status == .queued { rule.status = .ready }
            rule.current = nil
            rule.notification?.reset(at: now)
            rule.notification?.since = Int(now.timeIntervalSince1970) + 1
            if var checkpoint = try? components.checkpoint(id), checkpoint.draft != nil {
                checkpoint.draft = nil
                try components.saveCheckpoint(checkpoint, for: id)
            }
            if resuming {
                if let schedule = rule.schedule {
                    rule.next = try AutomationRule.nextTime(schedule, zone: rule.timeZone, weekday: rule.weekday, after: now)
                }
                if let dataset = rule.dataset { rule.dataRevision = components.datasets[dataset]?.revision }
            }
            components.rules[id] = try .encoding(rule)
        }
    }

    /// No network traffic on resume. Validate custody and the *current*
    /// installation and credential locally. A refreshable token may then renew
    /// on first authorized use. Failed / uncertain credentials need user review.
    private func checkResumption(_ id: UUID, host: Host, provider: OAuthProvider?) throws {
        guard let row = components.connections[id], row["id"]?.uuid == id,
              let installation = row["installation"]?.uuid,
              let package = installed?[installation.uuidString], package.installation == installation
        else { throw ComponentAdapterError.denied }
        try ComponentRegistry(workspace: host.directory).verifyContents(package)
        let vault = HostAccountVault(host: host)
        guard row["generation"] != nil else {
            _ = try vault.httpKey(for: id, in: self)
            return
        }
        let principal = try HostAccount.decode(row)
        try principal.validateOwner(in: self)
        try principal.validateAuthorization(in: self)
        let secret = try vault.read(principal)
        guard !principal.expired, AccountHost.status(secret) == "connected" else { throw ComponentAdapterError.denied }
        if principal.method == "oauth" {
            guard let provider, provider.accepts(secret, for: principal) else { throw ComponentAdapterError.denied }
            try provider.requireCurrent(for: principal, in: self)
        }
    }

    mutating func setAccountPaused(_ paused: Bool, account: UUID, connection: UUID?, host: Host,
                                   providers: [UUID:OAuthProvider], now: Date = .now) throws -> Set<UUID> {
        guard var identity = accounts.identities[account] else { throw Abort(.notFound) }
        let affected: Set<UUID>
        if let id = connection {
            guard var link = accounts.links[id], link.account == account, link.status != .disconnected
            else { throw Abort(.conflict) }
            guard link.paused != paused else { return [] }
            link.paused = paused
            accounts.links[id] = link
            affected = [id]
        } else {
            guard identity.paused != paused else { return [] }
            identity.paused = paused
            identity.generation = UUID()
            accounts.identities[account] = identity
            affected = Set(accounts.links.compactMap { $0.value.account == account ? $0.key : nil })
        }
        var resumed = Set<UUID>()
        // Legacy picker files expire after two minutes. Fence only the
        // affected grants, even if a client still holds a pre-pause file.
        context.connectionHandoffFloors = context.connectionHandoffFloors.filter { now.timeIntervalSince($0.value) < 120 }
        for id in affected {
            context.connectionHandoffFloors[id] = now
            accounts.links[id]?.generation = UUID()
            guard !paused, !identity.paused, accounts.links[id]?.paused == false,
                  accounts.links[id]?.status == .active else { continue }
            do {
                try checkResumption(id, host: host, provider: providers[id])
                resumed.insert(id)
            } catch {
                accounts.links[id]?.status = .reauthorizationRequired
            }
        }
        if paused { return try stopConnectionWork(affected, now: now) }
        let grants = Set(components.settings.compactMap { key, settings in
            settings["connection"]?.uuid.map(resumed.contains) == true ? key : nil
        })
        try resetConnectionSchedules(grants, now: now, resuming: true)
        return []
    }
}

extension OperationGateway {
    func pauseAccount(_ payload: CJ, device: UUID, service: AidesService) async throws -> CJ {
        try payload.fields("action workspaceID account connection revision paused hostCapabilities", "pauseAccount")
        let account = try payload.identifier("account")
        let connection = try payload["connection"].map { _ in try payload.identifier("connection") }
        let state = await service.store.snapshot()
        let scope = try policy.page(device, in: state)
        guard payload["workspaceID"]?.uuid == scope.workspace, registry.workspace == service.host.directory,
              let revision = payload["revision"]?.intValue, state.contextRevision == revision,
              let paused = payload["paused"]?.boolValue else { throw Abort(.conflict) }
        var candidates = [UUID:OAuthProvider]()
        if !paused {
            for (id, link) in state.accounts.links where link.account == account && (connection == nil || connection == id) {
                guard let row = state.components.connections[id], row["method"] == .string("oauth"),
                      let principal = try? HostAccount.decode(row) else { continue }
                candidates[id] = await OAuthCoordinator.current.profile(for: principal, in: state)
            }
        }
        let (next, revoked) = try await service.store.update { [candidates] current in
            guard try policy.page(device, in: current) == scope else { throw Abort(.forbidden) }
            try current.editContext(revision, device: device)
            let revoked = try current.setAccountPaused(paused, account: account, connection: connection,
                                                       host: service.host, providers: candidates)
            return (current.contextRevision ?? 0, revoked)
        }
        if paused {
            await AccountConnectionWork.shared.cancelStale(in: service.store)
            await OAuthCoordinator.current.invalidateSuspended(in: await service.store.snapshot(), store: service.store)
        }
        await ServiceApprovals.shared.invalidate(service.store, operations: revoked)
        return .object(["revision":.int(next)])
    }
}

extension HostRequest {
    /// Call inside the final state transaction, including for private draft
    /// writes that do not perform a network request.
    func checkConnectionLease(in state: ServerState) throws {
        guard let id = settings["connection"]?.uuid else {
            guard accountLease == nil else { throw ComponentAdapterError.denied }
            return
        }
        let current = try capability == "account" ? state.connectionEpoch(id) : state.connectionLease(id)
        if let accountLease, accountLease != current { throw ComponentAdapterError.denied }
    }
}

/// One interruption handle per live connection operation. The store and the
/// lease identify the owner, not a label or an ID from another workspace.
/// Cancellation is best effort. The persistent checks still fence operations
/// that already reached a remote service or ignore cancellation.
actor AccountConnectionWork {
    static let shared = AccountConnectionWork()

    private struct Entry {
        let store: ObjectIdentifier
        let connection: UUID
        let epoch: UUID
        let task: Task<CJ, any Error>
    }
    private var active = [UUID:Entry]()

    func run(in store: StateStore<ServerState>, connection: UUID,
             operation: @escaping @Sendable () async throws -> CJ) async throws -> CJ {
        try Task.checkCancellation()
        let epoch = try await store.snapshot().connectionEpoch(connection)
        let key = UUID()
        let task = Task {
            try Task.checkCancellation()
            guard try await store.snapshot().connectionEpoch(connection) == epoch else { throw ComponentAdapterError.denied }
            let result = try await operation()
            try Task.checkCancellation()
            guard try await store.snapshot().connectionEpoch(connection) == epoch else { throw ComponentAdapterError.denied }
            return result
        }
        active[key] = Entry(store:ObjectIdentifier(store), connection:connection, epoch:epoch, task:task)
        defer { active[key] = nil }
        do {
            return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        } catch is CancellationError where !Task.isCancelled {
            throw ComponentAdapterError.denied
        }
    }

    func cancelStale(in store: StateStore<ServerState>) async {
        await GoogleDrivePickerFlows.shared.invalidate(in:store)
        let candidates = active.filter { $0.value.store == ObjectIdentifier(store) }
        guard !candidates.isEmpty else { return }
        let current = await store.snapshot()
        for (_, entry) in candidates where (try? current.connectionEpoch(entry.connection)) != entry.epoch {
            entry.task.cancel()
        }
    }
}
