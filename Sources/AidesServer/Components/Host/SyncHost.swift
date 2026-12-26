import AidesCore
import Foundation

enum SyncHost {
    static func execute(_ request: HostRequest, adapters: [any ServiceAdapter.Type] = ServiceHost.adapters,
                        transport: ServiceTransport = .init()) async throws -> CJ {
        try await request.check()
        let state = await request.store.snapshot()
        guard request.caller == "automation", request.action == "refresh", request.capability == "sync",
              let key = state.components.rules.first(where: { $0.value["current"]?.uuid == request.id })?.key,
              let rule = try? state.ownedRule(key, event: request.id), rule.isSync(in: state),
              rule.binding == request.binding.id, rule.input == request.input,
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
            try Task.checkCancellation()
            let issue = SyncIssue(error)
            try await request.store.update { current in
                var active = try current.ownedRule(key, event: request.id)
                active.syncIssue = issue
                // A conflicted page may reflect a changed ordering or an invalid
                // provider response. Do not resume the same broken draft forever.
                if issue == .conflict || issue == .limit || issue == .invalid {
                    var checkpoint = try current.components.checkpoint(key)
                    checkpoint?.draft = nil
                    if let checkpoint { try current.components.saveCheckpoint(checkpoint, for: key) }
                }
                current.components.rules[key] = try .encoding(active)
            }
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
            checkpoint?.mode != mode || checkpoint?.selector != request.selector {
            checkpoint = nil
        }
        var work = checkpoint ?? SyncCheckpoint(lock: rule.lock, queryVersion: queryVersion,
                                                mode: mode, selector: request.selector)
        while work.draft?.complete != true {
            try await budget.check()
            let page = try await fetch(work.cursor, work.cursor.baseline == nil ? [:] : work.committed?.rows ?? [:])
            try await budget.check()
            try work.accept(page)
            try await request.store.update { [work] current in
                try Task.checkCancellation()
                let active = try current.ownedRule(key, event: request.id)
                guard active.lock == work.lock else { throw ComponentAdapterError.denied }
                try current.components.saveCheckpoint(work, for: key)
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
        try await check()
        guard route.action == "read", ["view", "widget"].contains(request.caller) else {
            throw ComponentAdapterError.denied
        }
        let state = await request.store.snapshot()
        var newest: SyncSnapshot?
        var lease: SyncLease?
        for (id, raw) in state.components.rules where raw["binding"]?.uuid == request.binding.id {
            guard let rule = try? state.automation(raw), rule.id == id,
                  rule.input == input, rule.operation == operation, rule.isSync(in: state),
                  let result = rule.visibleResult(in: state, to: request.device), let time = rule.lastRefresh,
                  let saved = try? state.components.checkpoint(id), saved.lock == rule.lock,
                  saved.queryVersion == queryVersion, let committed = saved.committed, saved.selector == request.selector,
                  time > (newest?.lastRefresh ?? 0) else { continue }
            newest = SyncSnapshot(result: project(result,committed.rows), lastRefresh: time, stale: rule.syncStale)
            lease = SyncLease(rule:id, reader:request.device, version:rule.version, lastRefresh:time, lock:rule.lock, result:result)
        }
        if let lease {
            syncLeases.withLock { $0[lease.rule] = lease }
        }
        try await check()
        return newest
    }
}
