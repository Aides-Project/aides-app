import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct TargetedSteeringDraftTests {
    @Test func delayedDraftCannotOutliveItsRequestOrAttempt() throws {
        let chat = UUID(), origin = UUID(), task = UUID(), attempt = UUID(), stream = UUID()
        var state = AppState()
        var run = RunSummary(title: "Reply", chatID: chat, id: task, inputMessageID: origin)
        run.status = .running
        run.followUpAttemptID = attempt
        state.tasks = [run]
        var drafts = ReplyDrafts()
        func draft(_ text: String, _ generation: Int, _ sequence: Int?, owner: UUID) -> ReplyPreview {
            .init(id: task, attemptID: generation == 1 ? stream : UUID(), chatID: chat,
                  originMessageID: origin, text: text, ownerAttemptID: owner,
                  streamGeneration: generation, steeringSequence: sequence)
        }
        func entry(_ index: Int, change: Bool) -> ChatFollowUp {
            var item = ChatFollowUp(id: UUID(), chatID: chat, taskID: task, originMessageID: origin,
                                    attemptID: attempt, mode: .steer, text: "Update", sequence: index,
                                    status: .received, queuedTaskID: nil)
            item.replacesDraft = change ? true : nil
            return item
        }
        let initial = draft("Old", 1, nil, owner: attempt)
        drafts.receive(initial)
        state.chatFollowUps = [entry(1, change: false)]
        #expect(drafts.preview(for: chat, in: state, progress: nil)?.text == "Old")
        state.chatFollowUps.append(entry(2, change: true))
        #expect(drafts.preview(for: chat, in: state, progress: nil) == nil)
        drafts.receive(draft("Old reply", 1, nil, owner: attempt))
        state.chatFollowUps[1].status = .applied
        #expect(drafts.preview(for: chat, in: state, progress: nil) == nil)
        let current = draft("New", 3, 2, owner: attempt)
        drafts.receive(try JSONDecoder().decode(ReplyPreview.self, from: JSONEncoder().encode(current)))
        drafts.receive(initial)
        #expect(drafts.preview(for: chat, in: state, progress: nil)?.text == "New")
        let resumed = UUID()
        state.tasks[0].followUpAttemptID = resumed
        drafts.receive(draft("Late", 4, 2, owner: attempt))
        #expect(drafts.preview(for: chat, in: state, progress: nil) == nil)
        drafts.receive(draft("Resumed", 1, 2, owner: resumed))
        #expect(drafts.preview(for: chat, in: state, progress: nil)?.text == "Resumed")
    }
}
