import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct WorkspaceSyncTests {
    private let workspace = UUID()
    private let generation = UUID()
    private let owner = UUID()
    private let origin = Message("Question", role: .user)
    private let later = Message("A second question", role: .user)
    private let chat: Chat
    private let task: RunSummary

    init() {
        var chat = Chat(title: "New", role: .task, awaitsAutomaticTitle: true)
        chat.messages = [origin, later]
        self.chat = chat
        var task = RunSummary(title: "Reply", chatID: chat.id)
        task.status = .running
        self.task = task
    }

    private func cursor(_ position: Int64) -> SyncCursor {
        SyncCursor(workspaceID: workspace, generation: generation, position: position)
    }

    private func event(_ seq: Int, phase: TaskPhase = .verified, status: WorkStatus = .running,
                       attempt: UUID? = nil) -> TaskProgress {
        TaskProgress(workspaceID: workspace, taskID: task.id, chatID: chat.id, originMessageID: origin.id,
                     attemptID: attempt ?? owner, sequence: seq, status: status, phase: phase,
                     verified: 0, missing: 0, date: .now)
    }

    private var baseline: SyncBootstrap {
        var state = AppState()
        state.tasks = [task]
        state.chats = [chat]
        return SyncBootstrap(state: state, cursor: cursor(0), progress: [event(1, phase: .started)])
    }

    private func page(_ position: Int64, _ events: [TaskProgress], reset: Bool = false) -> SyncPage {
        let commit = SyncCommit(position: position, previousRevision: 0, revision: 0, events: events,
                                patches: [], invalidate: false)
        return SyncPage(cursor: cursor(position), revision: 0, hasMore: false, reset: reset, commits: [commit])
    }

    @Test func oldServerBaselineAndDeltasMergeIntoOneTurn() throws {
        let http = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Fixtures/RunsV1/http")
        let baseline = try AppJSON.decoder().decode(SyncBootstrap.self,
            from: Data(contentsOf: http.appending(path: "baseline.json")))
        let page = try AppJSON.decoder().decode(SyncPage.self,
            from: Data(contentsOf: http.appending(path: "changes.json")))
        let merged = try WorkspaceSync(baseline).merging(page, into: baseline.state)
        let state = try #require(merged.state)
        let task = try #require(state.tasks.first)
        let chat = try #require(state.chats.first { $0.id == task.chatID })
        #expect(task.isChatReply && task.inputMessageID == nil && task.status == .completed)
        #expect(chat.messages.map(\.text) == ["Hello fixture", "模拟回复 · Hello fixture"])
        #expect(merged.sync.progress[task.id]?.originMessageID == chat.messages.first?.id)
        #expect(merged.sync.origins[task.id] == nil) // No expanded step row for a direct answer.
        #expect(chat.messages.last?.id == task.id)
        #expect(try merged.sync.merging(page, into: state).state == nil)
    }

    @Test func orderedPageAppliesFinalAtOriginOnceAndNeverRewindsPOST() throws {
        let before = baseline
        var finished = task
        finished.status = .completed
        let result = Message("Answer", role: .assistant, id: task.id)
        let patch = ReplyPatch(task: finished, chatID: chat.id, originMessageID: origin.id, message: result,
                               title: "Review")
        let filtered = SyncCommit(position: 1, previousRevision: 0, revision: 0, events: [], patches: [], invalidate: false)
        let done = event(2, phase: .completed, status: .completed)
        var metrics = UsageMetrics()
        metrics.requests = 1
        let commit = SyncCommit(position: 2, previousRevision: 0, revision: 1, events: [done, done],
                                patches: [patch, patch], metrics: metrics, invalidate: false)
        let page = SyncPage(cursor: cursor(2), revision: 1, hasMore: false, reset: false, commits: [filtered, commit])
        let initial = WorkspaceSync(before)
        let merged = try initial.merging(page, into: before.state)
        let state = try #require(merged.state)
        #expect(state.chats.first?.messages.map { $0.id } == [origin.id, task.id, later.id])
        #expect(state.chats.first?.title == "Review")
        #expect(state.tasks.first?.status == .completed)
        #expect(state.metrics.requests == 1)
        #expect(merged.events == [done])
        let repeated = try merged.sync.merging(page, into: state)
        #expect(repeated.state == nil && repeated.events.isEmpty)
        var post = state
        post.revision = 3
        let advanced = try initial.merging(page, into: post)
        #expect(advanced.state == nil && advanced.sync.cursor.position == 2 && advanced.events == [done])
    }

    @Test func changedPresentationWithSameIDRequiresFreshBootstrap() throws {
        let before = baseline
        var finished = task
        finished.status = .completed
        func patch(_ revision: Int) -> ReplyPatch {
            let block = MessageBlock(id: "b1", kind: "markdown", fallback: "Hello", text: "**Hello**")
            let answer = Message("Hello", role: .assistant, now: origin.createdAt, id: task.id,
                                 presentation: .init(revision: revision, blocks: [block]))
            return ReplyPatch(task: finished, chatID: chat.id, originMessageID: origin.id, message: answer)
        }
        func changes(_ revision: Int) -> SyncPage {
            let commit = SyncCommit(position: Int64(revision), previousRevision: revision - 1, revision: revision,
                                    events: [], patches: [patch(revision)], invalidate: false)
            return SyncPage(cursor: cursor(Int64(revision)), revision: revision, hasMore: false, reset: false,
                            commits: [commit])
        }
        let merged = try WorkspaceSync(before).merging(changes(1), into: before.state)
        let state = try #require(merged.state)
        #expect(state.chats[0].messages[1].presentation?.revision == 1)
        #expect(throws: WorkspaceSync.Repair.bootstrap) {
            try merged.sync.merging(changes(2), into: state)
        }
        #expect(merged.sync.cursor.position == 1 && state.chats[0].messages.count == 3)
    }

    @Test func invalidPageNeverAcknowledgesAPartialMerge() throws {
        let before = baseline
        let sync = WorkspaceSync(before)
        let invalidation = SyncCommit(position: 1, previousRevision: 0, revision: 1,
                                      events: [], patches: [], invalidate: true)
        let invalid = SyncPage(cursor: cursor(1), revision: 1, hasMore: false, reset: false, commits: [invalidation])
        let gap = SyncPage(cursor: cursor(0), revision: 3, hasMore: false, reset: false, commits: [])
        for bad in [invalid, gap, page(1, [], reset: true), page(2, [event(2)]),
                    page(1, [event(2), event(3, attempt: UUID())])] {
            #expect(throws: WorkspaceSync.Repair.bootstrap) { try sync.merging(bad, into: before.state) }
            #expect(sync.cursor == before.cursor && sync.progress[task.id]?.sequence == 1)
        }
        let valid = try sync.merging(page(1, [event(2)]), into: before.state)
        #expect(valid.state == nil && valid.events.count == 1)
    }

    @Test func draftIdentityUsesTaskOriginOwnerAndStreamEvenAtEqualLength() {
        var drafts = ReplyDrafts()
        let current = baseline
        let old = UUID()
        func draft(_ text: String, generation: Int, attempt: UUID, originID: UUID) -> ReplyPreview {
            ReplyPreview(id: task.id, attemptID: UUID(), chatID: chat.id, originMessageID: originID,
                         text: text, ownerAttemptID: attempt, streamGeneration: generation)
        }
        var progress = WorkspaceSync(current).progress
        drafts.receive(draft("X", generation: 1, attempt: old, originID: later.id))
        #expect(drafts.preview(for: chat.id, in: current.state, progress: progress) == nil)
        drafts.receive(draft("A", generation: 1, attempt: old, originID: origin.id))
        drafts.receive(draft("B", generation: 1, attempt: owner, originID: origin.id))
        drafts.receive(draft("C", generation: 2, attempt: owner, originID: origin.id))
        drafts.receive(draft("B", generation: 1, attempt: owner, originID: origin.id))
        drafts.receive(draft("D", generation: 9, attempt: old, originID: origin.id))
        #expect(drafts.preview(for: chat.id, in: current.state, progress: progress)?.text == "C")
        drafts.receive(draft("", generation: 3, attempt: owner, originID: origin.id))
        drafts.receive(draft("Late", generation: 2, attempt: owner, originID: origin.id))
        #expect(drafts.preview(for: chat.id, in: current.state, progress: progress) == nil)
        drafts.receive(draft("Retry", generation: 4, attempt: owner, originID: origin.id))
        #expect(drafts.preview(for: chat.id, in: current.state, progress: progress)?.text == "Retry")
        progress[task.id] = event(3, phase: .started, attempt: UUID())
        #expect(drafts.preview(for: chat.id, in: current.state, progress: progress) == nil)
        var stopped = current.state
        stopped.tasks[0].status = .cancelled
        #expect(drafts.preview(for: chat.id, in: stopped, progress: nil) == nil)
    }

    @Test func summaryOriginMustMatchPatchesDraftsAndRowsWhenPresent() throws {
        var reply = RunSummary(title: "Reply", chatID: chat.id, id: task.id, inputMessageID: origin.id)
        reply.status = .running
        var state = baseline.state
        state.tasks = [reply]
        let rows = ChatReplyRows(chat: chat, tasks: [reply], origins: [reply.id: later.id])
        #expect(rows.byOrigin.isEmpty)
        var drafts = ReplyDrafts()
        drafts.receive(ReplyPreview(id: reply.id, attemptID: UUID(), chatID: chat.id,
                                    originMessageID: later.id, text: "wrong origin"))
        #expect(drafts.preview(for: chat.id, in: state, progress: nil) == nil)
        drafts.receive(ReplyPreview(id: reply.id, attemptID: UUID(), chatID: chat.id,
                                    originMessageID: origin.id, text: "right origin"))
        #expect(drafts.preview(for: chat.id, in: state, progress: nil)?.text == "right origin")

        for incoming in [reply, task] {
            let patch = ReplyPatch(task: incoming, chatID: chat.id, originMessageID: later.id)
            let commit = SyncCommit(position: 1, previousRevision: 0, revision: 1, events: [],
                                    patches: [patch], invalidate: false)
            let changes = SyncPage(cursor: cursor(1), revision: 1, hasMore: false, reset: false, commits: [commit])
            #expect(throws: WorkspaceSync.Repair.bootstrap) {
                try WorkspaceSync(baseline).merging(changes, into: state)
            }
        }
    }

    @Test func legacyNonReplyCannotOccupySendOrProduceDraftRowsAndPatches() throws {
        let payload = """
        {"id":"\(task.id)","threadID":"\(chat.id)","kind":"conversation","title":"Former worker",
         "instruction":"synthetic","parentID":"\(UUID())","approvedCloud":false,
         "status":"running","createdAt":0,"updatedAt":1}
        """
        let old = try JSONDecoder().decode(RunSummary.self, from: Data(payload.utf8))
        #expect(!old.isPendingReply)
        #expect(task.isPendingReply)
        var state = baseline.state
        state.tasks = [old]
        let rows = ChatReplyRows(chat: chat, tasks: state.tasks, origins: [old.id: origin.id])
        #expect(rows.byOrigin.isEmpty && !rows.hasDetachedPending)
        var drafts = ReplyDrafts()
        drafts.receive(ReplyPreview(id: old.id, attemptID: UUID(), chatID: chat.id,
                                    originMessageID: origin.id, text: "discard"))
        #expect(drafts.preview(for: chat.id, in: state, progress: nil) == nil)

        let patch = ReplyPatch(task: old, chatID: chat.id, originMessageID: origin.id)
        let commit = SyncCommit(position: 1, previousRevision: 0, revision: 1, events: [],
                                patches: [patch], invalidate: false)
        let page = SyncPage(cursor: cursor(1), revision: 1, hasMore: false, reset: false, commits: [commit])
        #expect(throws: WorkspaceSync.Repair.bootstrap) {
            try WorkspaceSync(baseline).merging(page, into: baseline.state)
        }
    }

    @Test func legacyReplyWithoutAnOriginRetainsItsErrorAndAllowsANewMessage() {
        for status in [WorkStatus.waiting, .failed] {
            var stopped = task
            stopped.status = status
            stopped.error = "Historical error"
            #expect(!stopped.isPendingReply)
            let rows = ChatReplyRows(chat: chat, tasks: [stopped], origins: nil)
            #expect(rows.byOrigin.isEmpty && !rows.hasDetachedPending)
            #expect(rows.legacyErrors.first?.error == stopped.error)
        }
    }

    @Test func bootstrap404AloneEnablesLegacyPath() async throws {
        var snapshots = 0
        for status in [401, 500, 404] {
            let source = WorkspaceSubscriptions.Source(state: { _ in
                snapshots += 1
                return baseline.state
            }, preview: { _ in throw CancellationError() }, sync: .init(bootstrap: {
                throw ServerError.response(status: status, message: "Test")
            }, changes: { _ in throw CancellationError() }, progress: { _, _ in throw CancellationError() }))
            do {
                let connection = try await source.connect()
                #expect(status == 404 && connection.sync == nil)
            } catch ServerError.response(let error, _) { #expect(error == status && status != 404) }
        }
        #expect(snapshots == 1)
    }

    @Test func lossDuringGapRepairRetriesAtLastConfirmedCursorAndUsesLiveState() async throws {
        let polls = WorkspaceSubscriptions()
        var state = baseline.state
        var requested = [Int64]()
        var repairs = [Int]()
        var interrupted = 0
        var merged = [Int]()
        var bootstraps = 0
        let source = WorkspaceSubscriptions.Source(state: { _ in
            Issue.record("No old event poll or hidden state refresh expected")
            throw CancellationError()
        }, preview: { _ in throw ServerError.response(status: 404, message: "") }, sync: .init(bootstrap: {
            bootstraps += 1
            return baseline
        }, changes: { cursor in
            requested.append(cursor.position)
            return page(1, [event(4)])
        }, progress: { id, after in
            #expect(id == task.id)
            repairs.append(after)
            if repairs.count == 1 { throw URLError(.networkConnectionLost) }
            state.revision = 2
            return TaskProgressPage(events: [event(after + 1)], reset: false, hasMore: after == 1)
        }), pause: { _ in })
        let connection = try await source.connect()
        let poll = polls.start(using: source, after: connection.sync, state: { state }, revision: { state.revision }) { update in
            switch update {
            case .interrupted:
                interrupted += 1
            case .merged(let result):
                #expect(result.state == nil && result.sync.cursor.position == 1)
                merged = result.events.map { $0.sequence }
                polls.stop()
            default:
                Issue.record("Unexpected fallback")
                polls.stop()
            }
        }
        await poll.value
        #expect(bootstraps == 1 && requested == [0, 0] && repairs == [1, 1, 2])
        #expect(interrupted == 1 && merged == [2, 3, 4])
    }

    @Test(arguments: [false, true])
    func rollbackAndExpiredGapRefreshOnceThenRevokeWithoutDowngrade(expired: Bool) async {
        let polls = WorkspaceSubscriptions()
        var loaded = 0
        var calls = [Int64]()
        var revoked = false
        let source = WorkspaceSubscriptions.Source(state: { _ in
            Issue.record("Must not downgrade on revoked pairing")
            throw CancellationError()
        }, preview: { _ in throw ServerError.response(status: 404, message: "") }, sync: .init(bootstrap: {
            loaded += 1
            return SyncBootstrap(state: baseline.state, cursor: cursor(7), progress: [event(5)])
        }, changes: { after in
            calls.append(after.position)
            if after.position != 0 { throw ServerError.response(status: 401, message: "") }
            return page(1, [event(5)], reset: !expired)
        }, progress: { _, _ in
            #expect(expired)
            return TaskProgressPage(summary: event(5), events: [], reset: true, hasMore: false)
        }))
        let poll = polls.start(using: source, after: WorkspaceSync(baseline), state: { baseline.state },
                               revision: { 0 }) { update in
            switch update {
            case .baseline(let fresh):
                #expect(fresh.sync?.progress[task.id]?.sequence == 5)
            case .revoked:
                revoked = true
                polls.stop()
            default:
                Issue.record("Invalidated page leaked partial state")
                polls.stop()
            }
        }
        await poll.value
        #expect(revoked && loaded == 1 && calls == [0, 7])
    }

    @Test func staleRepairCannotRevokeReplacementPairing() async throws {
        let polls = WorkspaceSubscriptions()
        let stream = AsyncStream<CheckedContinuation<TaskProgressPage, Error>>.makeStream()
        var next = stream.stream.makeAsyncIterator()
        let source = WorkspaceSubscriptions.Source(state: { _ in throw CancellationError() },
            preview: { _ in throw ServerError.response(status: 404, message: "") }, sync: .init(bootstrap: {
                baseline
            }, changes: { _ in
                page(1, [event(4)])
            }, progress: { _, _ in
                try await withCheckedThrowingContinuation { stream.continuation.yield($0) }
            }))
        let old = polls.start(using: source, after: WorkspaceSync(baseline), state: { baseline.state },
                              revision: { 0 }) { _ in Issue.record("Accepted an old pairing") }
        let repair = try #require(await next.next())
        var replacement = source
        replacement.sync = .init(bootstrap: { baseline }, changes: { _ in page(1, [event(2)]) },
                                 progress: { _, _ in throw CancellationError() })
        var applied = false
        let fresh = polls.start(using: replacement, after: WorkspaceSync(baseline), state: { baseline.state },
                                revision: { 0 }) { update in
            if case .merged(let value) = update { applied = value.events.last?.sequence == 2 }
            polls.stop()
        }
        repair.resume(throwing: ServerError.response(status: 401, message: "Old pairing"))
        await old.value
        await fresh.value
        #expect(applied && old.isCancelled)
    }

    @Test(arguments: [false, true])
    func replacingConnectionRejectsLatePostAndRevocation(denied: Bool) async throws {
        let lease = ConnectionRequests { Issue.record("Late revocation") }
        let stream = AsyncStream<CheckedContinuation<Int, Error>>.makeStream()
        var next = stream.stream.makeAsyncIterator()
        let pending = Task {
            try await lease.run {
                try await withCheckedThrowingContinuation { stream.continuation.yield($0) }
            }
        }
        let delayed = try #require(await next.next())
        lease.invalidate()
        if denied { delayed.resume(throwing: ServerError.response(status: 401, message: "")) }
        else { delayed.resume(returning: 1) }
        do {
            _ = try await pending.value
            Issue.record("Accepted late response")
        } catch is CancellationError {}
    }
}

extension WorkspaceSyncTests {
    @Test func privateAnswersExpireOfflineAndOlderClientsReadOnlyThePlaceholder() throws {
        let now = Date.now
        let answer = Message("Expired",role:.assistant)
        let expiry = now.addingTimeInterval(60)
        let value = answer.displaying("Temporary answer",until:expiry)
        let bytes = try JSONEncoder().encode(value)
        struct PriorClient: Decodable { let text: String }
        #expect(try JSONDecoder().decode(PriorClient.self,from:bytes).text == "Expired")
        var state = AppState()
        var row = chat
        row.messages = [origin,try JSONDecoder().decode(Message.self,from:bytes),later]
        state.chats = [row]
        #expect(state.chats[0].messages[1].text == "Temporary answer")
        #expect(state.expirePrivateReplies(through:now) == expiry)
        var disconnected = state
        #expect(disconnected.expirePrivateReplies(through:.distantFuture) == nil)
        #expect(state.expirePrivateReplies(through:expiry) == nil)
        for projection in [state,disconnected] {
            let messages = projection.chats[0].messages
            #expect(messages.map(\.id) == [origin.id,answer.id,later.id])
            #expect(messages[1].text == "Expired" && messages[1].privateReplyExpiry == nil)
            let data = try JSONEncoder().encode(messages)
            #expect(!String(decoding:data,as:UTF8.self).contains("Temporary answer"))
        }
        #expect(answer.displaying("Late",until:now.addingTimeInterval(-1)).text == "Expired")
        #expect(origin.displaying("Ignored",until:expiry).text == origin.text)
    }
}
