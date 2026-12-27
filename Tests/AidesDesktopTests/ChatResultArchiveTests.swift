import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ChatResultArchiveTests {
    private let work = UUID(), area = UUID(), project = UUID(), chatID = UUID(), attempt = UUID()
    private let user = Message("Check", role: .user)
    private let taskID = UUID()
    private var owner: ChatTurnIdentity {
        ChatTurnIdentity(workspaceID: work, areaID: area, projectID: project, chatID: chatID,
                         originMessageID: user.id, taskID: taskID, attemptID: attempt)
    }
    private var task: RunSummary {
        var task = RunSummary(title: "Reply", chatID: chatID, id: taskID, inputMessageID: user.id)
        task.status = .completed
        return task
    }
    private func rows(_ value: RunSummary, turn: ChatTurnIdentity?, otherWorkspace: Bool = false,
                      otherArea: Bool = false, removeOrigin: Bool = false, indexed: Bool = true) -> ChatReplyRows {
        var chat = Chat(title: "Project", role: .project, projectID: project, id: chatID)
        var answer = Message("All done", role: .assistant, id: taskID)
        answer.turnIdentity = turn
        chat.messages = [removeOrigin ? Message("Check", role: .user) : user, answer]
        return ChatReplyRows(chat: chat, tasks: [value, value], origins: indexed ? [value.id: user.id] : [:],
                             workspaceID: otherWorkspace ? UUID() : work,
                             project: Project(name: "Project", areaID: otherArea ? UUID() : area, id: project))
    }

    @Test func liveAndLegacyRowsStayAtInputAndACompletedTurnMovesOnlyOnce() {
        var live = task
        live.status = .running
        for index in [rows(live, turn: owner), rows(task, turn: nil)] {
            #expect(index.byOrigin[user.id]?.id == taskID)
            #expect(index.byAnswer.isEmpty)
        }
        let done = rows(task, turn: owner)
        #expect(done.byOrigin.isEmpty)
        #expect(done.byAnswer.count == 1 && done.byAnswer[taskID]?.id == taskID)
        for absent in [rows(task, turn: owner, otherWorkspace: true), rows(task, turn: owner, otherArea: true),
                       rows(task, turn: owner, removeOrigin: true), rows(task, turn: owner, indexed: false)] {
            #expect(absent.byAnswer.isEmpty && absent.byOrigin.isEmpty)
        }
    }

    @Test func operationDetailsMustMatchTheExactTerminalJournalPosition() {
        func event(_ seq: Int, _ id: UUID) -> TaskProgress {
            var result = TaskProgress(workspaceID: work, taskID: taskID, chatID: chatID, originMessageID: user.id,
                                      attemptID: id, sequence: seq, status: .completed, phase: .completed,
                                      verified: 0, missing: 0, date: .now)
            result.operation = .validate
            return result
        }
        let current = event(9, attempt)
        var details = OperationDetails(entries: [], sequence: 9)
        #expect(!details.belongsToAnswer(owner, event: current))
        details.plan = OperationPlan(event: current, steps: [.init(id: UUID(), action: .validate, status: .verified)])
        #expect(details.belongsToAnswer(owner, event: current))
        for stale in [event(8, attempt), event(9, UUID())] {
            #expect(!details.belongsToAnswer(owner, event: stale))
            details.plan = OperationPlan(event: stale, steps: [.init(id: UUID(), action: .validate, status: .verified)])
            #expect(!details.belongsToAnswer(owner, event: current))
        }
    }

    @Test func aDelayedAttemptCannotReplaceResultsEvenThroughAReset() throws {
        func event(_ attempt: UUID, _ seq: Int) -> TaskProgress {
            TaskProgress(workspaceID: work, taskID: taskID, chatID: chatID, originMessageID: user.id,
                         attemptID: attempt, sequence: seq, status: .completed, phase: .completed,
                         verified: 0, missing: 0, date: .now)
        }
        var history = ReplyHistory()
        let final = event(attempt, 7)
        try history.append(.init(summary: final, events: [], reset: true, hasMore: false),
                           for: task, origin: user.id, turn: owner)
        for stale in [event(UUID(), 8), event(attempt, 0), event(attempt, 6), event(attempt, 8)] {
            #expect(throws: ServerError.self) {
                try history.append(.init(summary: stale, events: [], reset: true, hasMore: false),
                                   for: task, origin: user.id, turn: owner)
            }
            #expect(history.events == [final])
        }
    }
}
