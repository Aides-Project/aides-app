import AidesCore
import Foundation

/// The two long polls share the lifetime of one verified connection. A revision
/// or preview cursor has meaning only inside that connection, even on re-pair.
@MainActor
final class WorkspaceSubscriptions {
    struct Baseline {
        let state: AppState
        let sync: WorkspaceSync?
    }

    enum Update {
        case baseline(Baseline)
        case merged(WorkspaceSync.Merge)
        case snapshot(AppState)
        case draft(ReplyPreview)
        case interrupted
        case revoked
    }

    @MainActor struct Incremental {
        let bootstrap: () async throws -> SyncBootstrap
        let changes: (SyncCursor) async throws -> SyncPage
        let progress: (UUID, Int) async throws -> TaskProgressPage
    }

    @MainActor struct Source {
        let state: (Int?) async throws -> AppState
        let preview: (ReplyPreview?) async throws -> ReplyPreviewUpdate
        var sync: Incremental?
        var pause: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

        func connect() async throws -> Baseline {
            if let sync {
                do {
                    let initial = try await sync.bootstrap()
                    return Baseline(state: initial.state, sync: WorkspaceSync(initial))
                } catch ServerError.response(404, _) {
                    // Only a missing bootstrap route selects the old protocol.
                }
            }
            try Task.checkCancellation()
            return Baseline(state: try await state(nil), sync: nil)
        }

        static func server(_ client: ServerClient) -> Source {
            Source(state: { revision in
                guard let revision else { return try await client.get(["state"]) }
                return try await client.get(["events"], query: [
                    URLQueryItem(name: "after", value: String(revision))
                ])
            }, preview: { previous in
                let query = previous.map {
                    [URLQueryItem(name: "after", value: $0.attemptID.uuidString),
                     URLQueryItem(name: "bytes", value: String($0.text.utf8.count))]
                } ?? []
                return try await client.get(["reply-preview"], query: query)
            }, sync: Incremental(bootstrap: {
                try await client.get(["sync", "bootstrap"])
            }, changes: { cursor in
                try await client.get(["sync", "changes"], query: [URLQueryItem(name: "after", value: cursor.token)])
            }, progress: { task, after in
                try await client.get(["tasks", task.uuidString, "progress"],
                                     query: [URLQueryItem(name: "after", value: String(after))])
            }))
        }
    }

    private var generation = UUID()
    private var polling: Task<Void, Never>?

    func stop() {
        generation = UUID()
        polling?.cancel()
        polling = nil
    }

    @discardableResult
    func start(
        using source: Source, after sync: WorkspaceSync? = nil,
        state: @escaping () -> AppState? = { nil }, revision: @escaping () -> Int?,
        receive: @escaping (Update) -> Void
    ) -> Task<Void, Never> {
        stop()
        let session = Session(source: source, revision: revision, state: state, receive: receive,
                              current: { [weak self, generation] in self?.generation == generation && !Task.isCancelled })
        let task = Task {
            async let states: Void = session.poll(sync)
            async let drafts: Void = session.pollDrafts()
            _ = await (states, drafts)
        }
        polling = task
        return task
    }

    @MainActor private struct Session {
        let source: Source
        let revision: () -> Int?
        let state: () -> AppState?
        let receive: (Update) -> Void
        let current: () -> Bool

        func poll(_ initial: WorkspaceSync?) async {
            guard let api = source.sync, var confirmed = initial else { return await pollState() }
            var delay = 1
            var refreshing = false
            var resets = 0
            while current() {
                do {
                    if refreshing {
                        if resets > 0 { try await source.pause(.seconds(min(8, resets))) }
                        guard current() else { return }
                        let baseline = try await source.connect()
                        guard current() else { return }
                        receive(.baseline(baseline))
                        guard let sync = baseline.sync else { return await pollState() }
                        // A normal business invalidation (settings, membership,
                        // layout) advances the journal via a new baseline. Only
                        // throttle repeated resets that fail to make progress.
                        let advanced = sync.cursor.workspaceID == confirmed.cursor.workspaceID &&
                            sync.cursor.generation == confirmed.cursor.generation &&
                            sync.cursor.position > confirmed.cursor.position
                        resets = advanced ? 0 : min(8, resets + 1)
                        delay = 1
                        confirmed = sync
                        refreshing = false
                    }
                    guard current() else { return }
                    let page = try await api.changes(confirmed.cursor)
                    guard current() else { return }
                    let merge = try await repairAndMerge(page, after: confirmed, using: api)
                    guard current() else { return }
                    receive(.merged(merge))
                    confirmed = merge.sync
                    delay = 1
                    resets = 0
                } catch WorkspaceSync.Repair.bootstrap,
                        ServerError.response(404, _) where !refreshing {
                    refreshing = true
                } catch {
                    guard current() else { return }
                    if (error as? ServerError)?.isUnauthorized == true {
                        receive(.revoked)
                        return
                    }
                    receive(.interrupted)
                    try? await source.pause(.seconds(delay))
                    delay = min(8, delay * 2)
                }
            }
        }

        private func repairAndMerge(_ page: SyncPage, after confirmed: WorkspaceSync,
                                    using api: Incremental) async throws -> WorkspaceSync.Merge {
            var repairs = [UUID: [TaskProgress]]()
            while current(), let latest = state() {
                do {
                    // Re-read state after every await. A successful POST while
                    // filling a gap must never be undone by an older patch.
                    return try confirmed.merging(page, into: latest, repairs: repairs)
                } catch let WorkspaceSync.Repair.gap(task, after, through) {
                    let fill = try await api.progress(task, after)
                    guard current() else { throw CancellationError() }
                    let items = fill.events.filter { $0.sequence <= through }
                    guard !fill.reset, let last = items.last, last.sequence > after,
                          last.sequence == through || fill.hasMore else { throw WorkspaceSync.Repair.bootstrap }
                    repairs[task, default: []].append(contentsOf: items)
                }
            }
            throw CancellationError()
        }

        private func pollState() async {
            var supportsEvents = true
            while current(), let after = revision() {
                do {
                    let next = try await source.state(supportsEvents ? after : nil)
                    guard current() else { return }
                    if let latest = revision(), next.revision >= latest { receive(.snapshot(next)) }
                    if next.revision <= after || !supportsEvents { try await source.pause(.seconds(1)) }
                } catch ServerError.response(404, _) where supportsEvents {
                    supportsEvents = false
                } catch {
                    guard current() else { return }
                    if (error as? ServerError)?.isUnauthorized == true {
                        receive(.revoked)
                        return
                    }
                    receive(.interrupted)
                    try? await source.pause(.seconds(2))
                }
            }
        }

        func pollDrafts() async {
            var cursor: ReplyPreview?
            while current() {
                do {
                    let update = try await source.preview(cursor)
                    guard current() else { return }
                    cursor = update.preview
                    // Keep displaying the last draft until a durable transition.
                    if let cursor { receive(.draft(cursor)) }
                } catch ServerError.response(404, _) {
                    return
                } catch {
                    guard current() else { return }
                    if (error as? ServerError)?.isUnauthorized == true {
                        receive(.revoked)
                        return
                    }
                    try? await source.pause(.seconds(1))
                }
            }
        }
    }
}
