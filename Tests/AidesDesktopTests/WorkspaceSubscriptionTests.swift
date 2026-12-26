import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct WorkspaceSubscriptionTests {
    private func state(_ revision: Int) -> AppState {
        var value = AppState()
        value.revision = revision
        return value
    }

    private let draft = ReplyPreview(id: UUID(), attemptID: UUID(), chatID: UUID(), originMessageID: UUID(), text: "草稿")
    private let unsupported = ServerError.response(status: 404, message: "Old host")
    private let revoked = ServerError.response(status: 401, message: "Revoked")

    @Test(arguments: [true, false])
    func consecutiveInvalidationsThrottleOnlyStalledBaselines(advancing: Bool) async {
        let subscriptions = WorkspaceSubscriptions()
        let workspace = UUID(), generation = UUID()
        func cursor(_ value: Int) -> SyncCursor {
            SyncCursor(workspaceID: workspace, generation: generation, position: Int64(value))
        }
        func baseline(_ value: Int) -> SyncBootstrap {
            SyncBootstrap(state: state(value), cursor: cursor(value), progress: [])
        }
        var reads = 0, value = 0
        var sleeps = [Duration]()
        let source = WorkspaceSubscriptions.Source(state: { _ in throw unsupported },
            preview: { _ in throw unsupported }, sync: .init(bootstrap: {
                reads += 1
                return baseline(advancing ? reads : 0)
            }, changes: { after in
                #expect(after == cursor(value))
                let next = value + 1
                let commit = SyncCommit(position: Int64(next), previousRevision: value, revision: next,
                                        events: [], patches: [], invalidate: true)
                return SyncPage(cursor: cursor(next), revision: next, hasMore: false, reset: false, commits: [commit])
            }, progress: { _, _ in throw unsupported }), pause: { sleeps.append($0) })
        let task = subscriptions.start(using: source, after: WorkspaceSync(baseline(0)),
                                       state: { state(value) }, revision: { value }) { update in
            guard case .baseline(let result) = update else {
                Issue.record("Expected a baseline for each invalidation")
                subscriptions.stop()
                return
            }
            value = result.state.revision
            if reads == 4 { subscriptions.stop() }
        }
        await task.value
        #expect(value == (advancing ? 4 : 0))
        #expect(sleeps == (advancing ? [] : [.seconds(1), .seconds(2), .seconds(3)]))
    }

    @Test(arguments: [false, true])
    func replacingConnectionRejectsLateStateDraftAndRevocation(revokedWhileSwitching: Bool) async throws {
        let subscriptions = WorkspaceSubscriptions()
        let states = AsyncStream<CheckedContinuation<AppState, Error>>.makeStream()
        let drafts = AsyncStream<CheckedContinuation<ReplyPreviewUpdate, Error>>.makeStream()
        var nextState = states.stream.makeAsyncIterator()
        var nextDraft = drafts.stream.makeAsyncIterator()
        let oldSource = WorkspaceSubscriptions.Source(state: { _ in
            try await withCheckedThrowingContinuation { states.continuation.yield($0) }
        }, preview: { _ in
            try await withCheckedThrowingContinuation { drafts.continuation.yield($0) }
        })
        let old = subscriptions.start(using: oldSource, revision: { 900 }) { _ in
            Issue.record("Received an update from the old workspace")
        }
        let lateState = try #require(await nextState.next())
        let lateDraft = try #require(await nextDraft.next())

        var current = 1
        let replacement = WorkspaceSubscriptions.Source(state: { after in
            #expect(after == 1)
            return state(2)
        }, preview: { previous in
            #expect(previous == nil)
            throw unsupported
        })
        let fresh = subscriptions.start(using: replacement, revision: { current }) { change in
            if case .snapshot(let value) = change { current = value.revision }
            subscriptions.stop()
        }
        if revokedWhileSwitching {
            lateState.resume(throwing: revoked)
            lateDraft.resume(throwing: revoked)
        } else {
            lateState.resume(returning: state(901))
            lateDraft.resume(returning: ReplyPreviewUpdate(preview: draft))
        }
        await old.value
        await fresh.value
        #expect(old.isCancelled)
        #expect(current == 2)
    }

    @Test func fallbackUsesStateOnlyForThisConnection() async {
        let subscriptions = WorkspaceSubscriptions()
        var cursors = [Int?]()
        var received = [Int]()
        for _ in 0..<2 {
            let source = WorkspaceSubscriptions.Source(state: { after in
                cursors.append(after)
                if after != nil { throw unsupported }
                return state(8)
            }, preview: { _ in throw unsupported })
            let task = subscriptions.start(using: source, revision: { 7 }) { update in
                if case .snapshot(let snapshot) = update { received.append(snapshot.revision) }
                subscriptions.stop()
            }
            await task.value
        }
        #expect(cursors == [7, nil, 7, nil])
        #expect(received == [8, 8])
    }

    @Test func replyCursorResetsAcrossReconnectAndRevocationCancelsBothPolls() async {
        let subscriptions = WorkspaceSubscriptions()
        var received = [String]()
        var attempts = [UUID?]()
        for _ in 0..<2 {
            let blocked = AsyncStream<AppState>.makeStream()
            let source = WorkspaceSubscriptions.Source(state: { _ in
                var requests = blocked.stream.makeAsyncIterator()
                if let update = await requests.next() { return update }
                throw CancellationError()
            }, preview: { cursor in
                attempts.append(cursor?.attemptID)
                if cursor != nil { throw revoked }
                return ReplyPreviewUpdate(preview: draft)
            })
            let task = subscriptions.start(using: source, revision: { 0 }) { update in
                switch update {
                case .draft(let reply): received.append(reply.text)
                case .revoked: subscriptions.stop()
                default: Issue.record("Unexpected state after revocation")
                }
            }
            await task.value
            #expect(task.isCancelled)
        }
        #expect(attempts == [nil, draft.attemptID, nil, draft.attemptID])
        #expect(received == [draft.text, draft.text])
    }

    @Test func snapshotThatLostARaceWithAWriteCannotMoveRevisionBackwards() async {
        let subscriptions = WorkspaceSubscriptions()
        var current = 1
        var received = [Int]()
        let source = WorkspaceSubscriptions.Source(state: { after in
            if after == 1 {
                current = 4
                return state(3)
            }
            return state(5)
        }, preview: { _ in throw unsupported })
        let task = subscriptions.start(using: source, revision: { current }) { update in
            if case .snapshot(let value) = update { received.append(value.revision) }
            subscriptions.stop()
        }
        await task.value
        #expect(received == [5])
    }
}
