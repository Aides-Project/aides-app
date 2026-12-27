import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ChatProgressIndexTests {
    @Test func quickResultsSurviveLiveSyncAndReconnectButOrdinaryRepliesStayQuiet() throws {
        let cursor = SyncCursor(workspaceID: UUID(), generation: UUID(), position: 0)
        let end = SyncCursor(workspaceID: cursor.workspaceID, generation: cursor.generation, position: 1)
        let origin = UUID()
        let chat = UUID()
        let attempt = UUID()
        for hasOperations in [true, false] {
            var task = RunSummary(title: "Chat", chatID: chat, inputMessageID: origin)
            task.status = .completed
            task.hasOperations = hasOperations
            var state = AppState()
            state.tasks = [task]
            func event(_ seq: Int, _ phase: TaskPhase, _ status: WorkStatus) -> TaskProgress {
                TaskProgress(workspaceID: cursor.workspaceID, taskID: task.id, chatID: chat,
                             originMessageID: origin, attemptID: attempt, sequence: seq, status: status,
                             phase: phase, verified: 0, missing: 0, date: .now)
            }
            let done = event(3, .completed, .completed)
            let events = [event(1, .queued, .queued), event(2, .started, .running), done]
            let commit = SyncCommit(position: 1, previousRevision: 0, revision: 0, events: events,
                                    patches: [], invalidate: false)
            let page = SyncPage(cursor: end, revision: 0, hasMore: false, reset: false, commits: [commit])
            let start = WorkspaceSync(.init(state: state, cursor: cursor, progress: []))
            let live = try start.merging(page, into: state)
            #expect(live.sync.origins[task.id] == (hasOperations ? origin : nil))
            let archive = done.needsProgressRow(hasOperations: hasOperations) ? [task.id: origin] : [:]
            let reopened = WorkspaceSync(.init(state: state, cursor: end, progress: [], archivedProgress: archive))
            #expect(live.sync.origins == reopened.origins)
            var operation = done
            operation.operation = .validate
            #expect(operation.needsProgressRow(hasOperations: false))
        }
    }
}
