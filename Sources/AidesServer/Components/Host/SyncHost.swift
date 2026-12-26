import AidesCore
import Foundation

/// Carries no provider data. Only the credential matcher raises this error.
struct SyncCredentialReflection: Error {}

enum SyncHost {
    static func execute(_ request: HostRequest, adapters: [any ServiceAdapter.Type] = ServiceHost.adapters,
                        transport: ServiceTransport = .init()) async throws -> CJ {
        try await request.check()
        let state = await request.store.snapshot()
        guard request.caller == "automation", request.action == "refresh", request.capability == "sync",
              let key = state.components.rules.first(where: { $0.value["current"]?.uuid == request.id })?.key,
              let rule = try? state.ownedRule(key, event: request.id), rule.isSync(in: state),
              rule.binding == request.binding.id, try SyncCheckpoint.sameInput(rule.input, request.input),
              rule.executionDevice == request.device, rule.executor == nil || request.target == rule.executor,
              request.operation["id"] == .string(rule.operation)
        else { throw ComponentAdapterError.denied }

        let budget = SyncBudget(request: request, rule: key)
        do {
            let result = try await SyncBudget.$current.withValue(budget) {
                try await ServiceHost.execute(request, adapters: adapters, transport: transport)
            }
            try await budget.finish(result)
            return result
        } catch {
            let reflected = error is SyncCredentialReflection
            let issue = reflected ? SyncIssue.invalid : SyncIssue(error)
            if !reflected, !(error is SyncFailure), issue != .unknown { try Task.checkCancellation() }
            let previous = EncodedSyncCheckpoint(storedIn: state.components, for: key)
            try await request.store.update { current in
                var active = try current.ownedRule(key, event: request.id)
                active.syncIssue = issue
                // Do not lose the provider's account-wide backoff if the
                // process exits before finishAutomation settles the event.
                if case .throttled(let requested) = issue,
                   let connection = current.components.settings[active.binding]?["connection"]?.uuid {
                    let now = Int(Date.now.timeIntervalSince1970)
                    let until = min(253_402_300_799, now + max(60, requested))
                    let prior = current.components.syncThrottle?[connection] ?? 0
                    if current.components.syncThrottle == nil { current.components.syncThrottle = [:] }
                    current.components.syncThrottle?[connection] = max(prior, until)
                }
                // A conflicted page may reflect a changed ordering or an invalid
                // provider response. Do not resume the same broken draft forever.
                if reflected {
                    // Roll back only this invocation, including any earlier safe
                    // pages. Never restore a snapshot after a grant change.
                    guard active.lock == rule.lock else { throw ComponentAdapterError.denied }
                    current.components.sync?[key] = nil
                    if let previous { try current.components.saveCheckpoint(previous, for: key) }
                } else if issue == .conflict || issue == .limit || issue == .invalid {
                    var checkpoint = try current.components.checkpoint(key)
                    checkpoint?.draft = nil
                    if let checkpoint { try current.components.saveCheckpoint(checkpoint, for: key) }
                }
                current.components.rules[key] = try .encoding(active)
            }
            if reflected { throw ComponentAdapterError.invalid }
            throw error
        }
    }
}

extension ServiceSession {
    func sync(queryVersion: String, mode: SyncMode = .snapshot,
              fetch: @Sendable (ServiceSyncCursor) async throws -> ServiceSyncPage,
              project: @Sendable ([String:CJ]) throws -> CJ) async throws -> CJ {
        try await syncWithRows(queryVersion:queryVersion,mode:mode,fetch:{ cursor, _ in
            try await fetch(cursor)
        },project:project)
    }

    /// Some services have one watermark per folder. Only the trusted adapter
    /// receives its previously committed, lock- and query-matched rows.
    func syncWithRows(queryVersion: String, mode: SyncMode,
                      fetch: @Sendable (ServiceSyncCursor, [String:CJ]) async throws -> ServiceSyncPage,
                      project: @Sendable ([String:CJ]) throws -> CJ) async throws -> CJ {
        try await check()
        guard let budget = SyncBudget.current, route.action == "refresh",
              queryVersion.wholeMatch(of: /[a-zA-Z0-9._-]{1,64}/) != nil else { throw ComponentAdapterError.denied }
        try await budget.begin(request.id)
        let key = budget.rule
        let state = await request.store.snapshot()
        let rule = try state.ownedRule(key, event: request.id)
        var checkpoint = try? state.components.checkpoint(key)
        if checkpoint?.lock != rule.lock || checkpoint?.queryVersion != queryVersion ||
            checkpoint?.mode != mode || !SyncCheckpoint.sameSelector(checkpoint?.selector, request.selector) {
            checkpoint = nil
        }
        var work = checkpoint ?? SyncCheckpoint(lock: rule.lock, queryVersion: queryVersion,
                                                mode: mode, selector: request.selector)
        while work.draft?.complete != true {
            try await budget.check()
            let page = try await fetch(work.cursor, work.cursor.baseline == nil ? [:] : work.committed?.rows ?? [:])
            try await budget.check()
            try work.accept(page, profile: route.profile)
            // The output can be just a count. Check every persisted key and
            // string, including tombstones and cursors, after JSON unescaping.
            let encoded = try EncodedSyncCheckpoint(work)
            try checkProjection(JSONDecoder().decode(CJ.self, from: encoded.bytes))
            try await request.store.update { [lock = work.lock] current in
                try Task.checkCancellation()
                let active = try current.ownedRule(key, event: request.id)
                guard active.lock == lock else { throw ComponentAdapterError.denied }
                try current.components.saveCheckpoint(encoded, for: key)
            }
        }
        guard let rows = work.draft?.data.rows, let schema = request.operation["output"] else {
            throw ComponentAdapterError.invalid
        }
        let result = try project(rows)
        guard try JSONEncoder().encode(result).count <= 32_768 else { throw ComponentAdapterError.limit }
        do { try ComponentSchema.check(result, schema) }
        catch { throw ComponentAdapterError.invalid }
        try await budget.projected(result)
        return result
    }

    /// Exposes the projection only to an independently authorized read on the
    /// original binding, account and resource. Never to a model.
    func cachedSync(operation: String, input: CJ, queryVersion: String,
                    project: @Sendable (CJ, [String:CJ]) -> CJ = { result, _ in result }) async throws -> SyncSnapshot? {
        try await cachedSyncWithGrant(operation: operation, input: input, queryVersion: queryVersion) {
            result, rows, _ in project(result, rows)
        }
    }

    /// Only project the newest matching round. Derived readers such as local
    /// search also need the original refresh grant and the current read grant.
    func cachedSyncWithGrant(operation: String, input: CJ, queryVersion: String,
                             project: @Sendable (CJ, [String:CJ], DataPurposeGrant?) throws -> CJ) async throws -> SyncSnapshot? {
        try await check()
        guard route.action == "read", ["view", "widget"].contains(request.caller) else {
            throw ComponentAdapterError.denied
        }
        let state = await request.store.snapshot()
        let candidates = state.components.rules.filter { $0.value["binding"]?.uuid == request.binding.id }
            .sorted { ($0.value["lastRefresh"]?.intValue ?? 0, $0.key.uuidString) >
                      ($1.value["lastRefresh"]?.intValue ?? 0, $1.key.uuidString) }
        for (id, raw) in candidates {
            guard let rule = try? state.automation(raw), rule.id == id,
                  rule.operation == operation, try SyncCheckpoint.sameInput(rule.input, input), rule.isSync(in: state),
                  let result = rule.visibleResult(in: state, to: request.device), let time = rule.lastRefresh,
                  let saved = try? state.components.checkpoint(id), saved.lock == rule.lock,
                  saved.queryVersion == queryVersion, let committed = saved.committed,
                  SyncCheckpoint.sameSelector(saved.selector, request.selector), time > 0 else { continue }
            let lease = SyncLease(rule:id, reader:request.device, version:rule.version, lastRefresh:time,
                                  lock:rule.lock, result:result, publicationDigest:try saved.publicationDigest())
            syncLeases.withLock { $0[lease.rule] = lease }
            let value = try project(result, committed.rows, rule.purposeGrant)
            try await check()
            return SyncSnapshot(result:value, lastRefresh:time, stale:rule.syncStale)
        }
        try await check()
        return nil
    }
}
